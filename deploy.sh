#!/usr/bin/env bash
set -euo pipefail

PROFILE="${PROFILE:-dev}"
REGION="${REGION:-ca-central-1}"
STACK_NAME="${STACK_NAME:-aws-lambda-zig-demo}"
INTAKE_FUNCTION_NAME="${INTAKE_FUNCTION_NAME:-intake-lambda}"
QUERY_FUNCTION_NAME="${QUERY_FUNCTION_NAME:-query-lambda}"
SAM_ROUTE_OVERRIDES=''
for throttle_variable in SUBMISSION_THROTTLING_RATE_LIMIT SUBMISSION_THROTTLING_BURST_LIMIT \
    QUERY_THROTTLING_RATE_LIMIT QUERY_THROTTLING_BURST_LIMIT; do
    if [ "${!throttle_variable+x}" = x ]; then
        SAM_ROUTE_OVERRIDES+=" $throttle_variable "
    fi
done
unset throttle_variable
SUBMISSION_THROTTLING_RATE_LIMIT="${SUBMISSION_THROTTLING_RATE_LIMIT-200}"
SUBMISSION_THROTTLING_BURST_LIMIT="${SUBMISSION_THROTTLING_BURST_LIMIT-40}"
QUERY_THROTTLING_RATE_LIMIT="${QUERY_THROTTLING_RATE_LIMIT-600}"
QUERY_THROTTLING_BURST_LIMIT="${QUERY_THROTTLING_BURST_LIMIT-120}"
TIGER_BEETLE_PROCESSOR_NAME="${TIGER_BEETLE_PROCESSOR_NAME:-tiger-beetle-processor}"
TIGER_BEETLE_COMPLETION_PROCESSOR_NAME="${TIGER_BEETLE_COMPLETION_PROCESSOR_NAME:-tiger-beetle-completion-processor}"
SEAT_RESERVATION_PROCESSOR_NAME="${SEAT_RESERVATION_PROCESSOR_NAME-seat-reservation-processor}"
SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME="${SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME-seat-reservation-completion-processor}"
EXISTING_LEDGER_COUNTER_TABLE_NAME="${EXISTING_LEDGER_COUNTER_TABLE_NAME-}"
LEDGER_COUNTER_ID="${LEDGER_COUNTER_ID-global}"
TIGERBEETLE_CLUSTER_ID="${TIGERBEETLE_CLUSTER_ID:-0}"
TIGERBEETLE_ADDRESSES="${TIGERBEETLE_ADDRESSES:-10.200.0.2:3000}"
LAMBDA_PRINCIPAL="${LAMBDA_PRINCIPAL:-*}"
PASETO_PUBLIC_KEY="${PASETO_PUBLIC_KEY:-}"
GITHUB_CLIENT_ID="${GITHUB_CLIENT_ID:-}"
GITHUB_CLIENT_SECRET_ARN="${GITHUB_CLIENT_SECRET_ARN:-}"
PASETO_SIGNING_KEY_SECRET_ARN="${PASETO_SIGNING_KEY_SECRET_ARN:-}"
GITHUB_OAUTH_CALLBACK_URL="${GITHUB_OAUTH_CALLBACK_URL:-}"
GITHUB_BROWSER_REDIRECT_URIS="${GITHUB_BROWSER_REDIRECT_URIS:-}"
OPERATIONS_BROWSER_ORIGINS="${OPERATIONS_BROWSER_ORIGINS:-}"
LOCAL_AWS_LAMBDA_ROOT="${LOCAL_AWS_LAMBDA_ROOT:-../aws-lambda-zig}"
DRY_RUN=0
DEV=0
SAM_ONLY=0
CLEANUP=0
CHECK_URL=1
USE_LOCAL_LIBS=0
DEPLOYMENT_STARTED=0
DEPLOYMENT_ERROR_PHASE="deployment"
DEPLOYMENT_CONTROLLER="${DEPLOYMENT_CONTROLLER:-preserve_wireguard_state}"
DEPLOYMENT_PARAMETER_OVERRIDES=()
SAM_PARAMETER_OVERRIDES=()

usage() {
    cat <<'EOF'
Usage: ./deploy.sh [options]

Build, package, validate, and deploy the Zig Lambdas with AWS SAM. Existing
WireGuard gateway parameters are preserved. Use wireguard-gateway-setup.sh to
enable, reconfigure, or disable the gateway.
Full deployments inspect the exact change set before execution, preserve table
and allocator identities, and verify selected counter setup without repairing it.
First-time setup is explicit: ledger-counter.sh --counter-id ID init.

Options:
  --profile NAME         AWS CLI profile. Defaults to $PROFILE or dev.
  --region NAME          AWS region. Defaults to $REGION or ca-central-1.
  --stack-name NAME      CloudFormation stack name. Defaults to aws-lambda-zig-demo.
  --intake-function-name NAME
                         Intake Lambda name. Defaults to intake-lambda.
  --query-function-name NAME
                         Query Lambda name. Defaults to query-lambda.
  --submission-throttling-rate-limit NUMBER
                         POST /operations requests/second target. Defaults to 200.
  --submission-throttling-burst-limit INTEGER
                         POST /operations burst capacity. Defaults to 40.
  --query-throttling-rate-limit NUMBER
                         GET /operations/{id} requests/second target. Defaults to 600.
  --query-throttling-burst-limit INTEGER
                         GET /operations/{id} burst capacity. Defaults to 120.
                         Throttle settings apply to full deployment and --sam.
  --tiger-beetle-processor-name NAME
                         TigerBeetle processor name. Defaults to tiger-beetle-processor.
  --tiger-beetle-completion-processor-name NAME
                         Completion processor name. Defaults to tiger-beetle-completion-processor.
  --tigerbeetle-cluster-id ID
                         Unsigned decimal cluster ID. Defaults to 0.
  --seat-reservation-processor-name NAME
                         Seat submission name. Defaults to seat-reservation-processor.
  --seat-reservation-completion-processor-name NAME
                         Seat completion name. Defaults to seat-reservation-completion-processor.
  --existing-ledger-counter-table-name NAME
                         Reference a counter table in this account and Region.
                         Omit to create a stack-owned table.
  --ledger-counter-id ID  Counter record ID, 1–128 ASCII bytes. Defaults to global.
  --tigerbeetle-addresses ADDRESSES
                         Comma-separated replica addresses. Defaults to 10.200.0.2:3000.
  --lambda-principal VALUE
                         LAMBDA_PRINCIPAL environment value. Defaults to *.
  --use-local-libs       Use local dependency checkouts with zig build --fork.
                         aws_lambda defaults to ../aws-lambda-zig.
  --dev                  Build/package with persistent caches and sync only code
                         to an existing development stack. Skips SAM validation.
                         Automatically accepts SAM's development-stack confirmation.
  --sam                  Update an existing stack from template.yaml using deployed
                         Lambda artifacts. Applies Lambda configuration changes,
                         changed template defaults, and explicit route throttle overrides.
  --cleanup              Tear down the selected stack only. Permanently deletes
                         owned tables (all counters) and queued messages. Completes
                         guarded WireGuard disable first; preserves external resources.
  --dry-run              Build and validate. With --sam, prepare and inspect the
                         infrastructure change set without executing it.
  --no-url-check         Skip the post-deploy Operations API HTTP status checks.
  -h, --help             Show this help.

Environment overrides:
  PROFILE, REGION, STACK_NAME, INTAKE_FUNCTION_NAME, QUERY_FUNCTION_NAME,
  SUBMISSION_THROTTLING_RATE_LIMIT, SUBMISSION_THROTTLING_BURST_LIMIT,
  QUERY_THROTTLING_RATE_LIMIT, QUERY_THROTTLING_BURST_LIMIT,
  TIGER_BEETLE_PROCESSOR_NAME, TIGER_BEETLE_COMPLETION_PROCESSOR_NAME, TIGERBEETLE_CLUSTER_ID,
  TIGERBEETLE_ADDRESSES, LAMBDA_PRINCIPAL, PASETO_PRIVATE_KEY,
  SEAT_RESERVATION_PROCESSOR_NAME, SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME,
  EXISTING_LEDGER_COUNTER_TABLE_NAME, LEDGER_COUNTER_ID,
  PASETO_PUBLIC_KEY, LOCAL_AWS_LAMBDA_ROOT,
  GITHUB_CLIENT_ID, GITHUB_CLIENT_SECRET_ARN, PASETO_SIGNING_KEY_SECRET_ARN,
  GITHUB_OAUTH_CALLBACK_URL, GITHUB_BROWSER_REDIRECT_URIS, OPERATIONS_BROWSER_ORIGINS

Authentication:
  Full deployments require GITHUB_CLIENT_ID. Missing GITHUB_CLIENT_SECRET_ARN
  and PASETO_SIGNING_KEY_SECRET_ARN are read from the existing stack after SSO
  login, including during a full dry run. Supply both for a first deployment
  or to keep a full dry run offline.
  Deployments, cleanup, and ARN discovery require an SSO-backed AWS CLI profile.
  The script clears inherited static credentials, selects the configured profile,
  and runs aws sso login to obtain a fresh token before AWS inspection.

Local checks:
  Run ./check.sh separately for repository and loopback runtime checks; use
  --offline to omit runtime tests. Deployment builds and validates the packages;
  full deployment also validates the SAM template.
EOF
}

fail() {
    printf 'error: %s\n' "$1" >&2
    if [ "${DEPLOYMENT_STARTED:-0}" -eq 1 ] &&
        declare -F report_cloudformation_outcome >/dev/null
    then
        trap - ERR
        report_cloudformation_outcome "$DEPLOYMENT_ERROR_PHASE"
    fi
    exit 1
}

need_value() {
    if [ "$#" -lt 2 ]; then
        fail "missing value for $1"
    fi
    if [ -z "$2" ]; then
        fail "empty value for $1"
    fi
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

reject_retired_processor_overrides() {
    [ "${COMPLETION_PROCESSOR_NAME+x}" != x ] ||
        fail "COMPLETION_PROCESSOR_NAME is retired; unset it and use TIGER_BEETLE_COMPLETION_PROCESSOR_NAME"
    [ "${EXECUTION_FUNCTION_NAME+x}" != x ] ||
        fail "EXECUTION_FUNCTION_NAME is retired; unset it and use TIGER_BEETLE_PROCESSOR_NAME"
    [ "${COMPLETION_FUNCTION_NAME+x}" != x ] ||
        fail "COMPLETION_FUNCTION_NAME is retired; unset it and use TIGER_BEETLE_COMPLETION_PROCESSOR_NAME"
}

validate_route_throttles() {
    local variable
    for variable in SUBMISSION_THROTTLING_RATE_LIMIT QUERY_THROTTLING_RATE_LIMIT; do
        [[ "${!variable}" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
            fail "$variable must be a nonnegative decimal number"
    done
    for variable in SUBMISSION_THROTTLING_BURST_LIMIT QUERY_THROTTLING_BURST_LIMIT; do
        [[ "${!variable}" =~ ^[0-9]+$ ]] ||
            fail "$variable must be a nonnegative integer"
    done
}

validate_tiger_beetle_completion_processor_name() {
    [ -n "$TIGER_BEETLE_COMPLETION_PROCESSOR_NAME" ] ||
        fail "TIGER_BEETLE_COMPLETION_PROCESSOR_NAME must not be empty"
    [ "${#TIGER_BEETLE_COMPLETION_PROCESSOR_NAME}" -le 64 ] ||
        fail "TIGER_BEETLE_COMPLETION_PROCESSOR_NAME must be at most 64 characters"
    [[ "$TIGER_BEETLE_COMPLETION_PROCESSOR_NAME" =~ ^[A-Za-z0-9_-]+$ ]] ||
        fail "TIGER_BEETLE_COMPLETION_PROCESSOR_NAME must contain only letters, digits, hyphens, and underscores"
}

validate_tigerbeetle_configuration() {
    local cluster_id_normalized="$TIGERBEETLE_CLUSTER_ID"
    local cluster_id_max=340282366920938463463374607431768211455

    [[ "$TIGERBEETLE_CLUSTER_ID" =~ ^[0-9]+$ ]] ||
        fail "TIGERBEETLE_CLUSTER_ID must be an unsigned decimal integer"
    while [ "${#cluster_id_normalized}" -gt 1 ] &&
        [ "${cluster_id_normalized#0}" != "$cluster_id_normalized" ]
    do
        cluster_id_normalized="${cluster_id_normalized#0}"
    done
    if [ "${#cluster_id_normalized}" -gt "${#cluster_id_max}" ]; then
        fail "TIGERBEETLE_CLUSTER_ID must fit in an unsigned 128-bit integer"
    fi
    if [ "${#cluster_id_normalized}" -eq "${#cluster_id_max}" ] &&
        [[ "$cluster_id_normalized" > "$cluster_id_max" ]]
    then
        fail "TIGERBEETLE_CLUSTER_ID must fit in an unsigned 128-bit integer"
    fi

    [ -n "$TIGERBEETLE_ADDRESSES" ] ||
        fail "TIGERBEETLE_ADDRESSES must not be empty"
    [ "${#TIGERBEETLE_ADDRESSES}" -le 4096 ] ||
        fail "TIGERBEETLE_ADDRESSES must be at most 4096 characters"
    [[ ! "$TIGERBEETLE_ADDRESSES" =~ [[:space:]] ]] ||
        fail "TIGERBEETLE_ADDRESSES must not contain whitespace"
}

validate_seat_configuration() {
    local name
    for name in "$SEAT_RESERVATION_PROCESSOR_NAME" "$SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME"; do
        [ -n "$name" ] && [ "${#name}" -le 64 ] &&
            [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] ||
            fail "seat Lambda names must contain 1–64 letters, digits, hyphens, or underscores"
    done
    [ "${#LEDGER_COUNTER_ID}" -ge 1 ] && [ "${#LEDGER_COUNTER_ID}" -le 128 ] &&
        [[ "$LEDGER_COUNTER_ID" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] ||
        fail "LEDGER_COUNTER_ID must contain 1–128 ASCII bytes: alphanumeric first, then letters, digits, '.', '_' or '-'"
    if [ -n "$EXISTING_LEDGER_COUNTER_TABLE_NAME" ]; then
        [ "${#EXISTING_LEDGER_COUNTER_TABLE_NAME}" -ge 3 ] &&
            [ "${#EXISTING_LEDGER_COUNTER_TABLE_NAME}" -le 255 ] &&
            [[ "$EXISTING_LEDGER_COUNTER_TABLE_NAME" =~ ^[A-Za-z0-9_.-]+$ ]] ||
            fail "EXISTING_LEDGER_COUNTER_TABLE_NAME must be a 3–255 character physical table name"
    fi
}

validate_github_exchange_configuration() {
    local variable arn
    local client_id_pattern='^[A-Za-z0-9_-][A-Za-z0-9._-]{0,255}$'
    local secret_arn_pattern='^arn:[a-z0-9-]+:secretsmanager:([a-z0-9-]+):[0-9]{12}:secret:[A-Za-z0-9/_+=.@-]+-[A-Za-z0-9]{6}$'
    [[ "$GITHUB_CLIENT_ID" =~ $client_id_pattern ]] ||
        fail "GITHUB_CLIENT_ID must be the public OAuth App client ID"
    for variable in GITHUB_CLIENT_SECRET_ARN PASETO_SIGNING_KEY_SECRET_ARN; do
        arn="${!variable}"
        [[ "$arn" =~ $secret_arn_pattern && "${BASH_REMATCH[1]}" = "$REGION" ]] ||
            fail "$variable must be a complete Secrets Manager ARN in the deployment Region"
    done
    [ "$GITHUB_CLIENT_SECRET_ARN" != "$PASETO_SIGNING_KEY_SECRET_ARN" ] ||
        fail "GitHub exchange requires two distinct secrets"
    validate_github_browser_configuration
}

load_stack_authentication_arns() {
    local stack_parameters binding variable parameter value

    need_command jq
    if ! stack_parameters="$(aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query "Stacks[0].Parameters[?ParameterKey=='GitHubClientSecretArn' || ParameterKey=='PasetoSigningKeySecretArn']" \
        --output json --profile "$PROFILE" --region "$REGION" 2>&1)"
    then
        case "$stack_parameters" in
            *"does not exist"*) return 0 ;;
            *) fail "could not read authentication secret ARN references from stack $STACK_NAME" ;;
        esac
    fi

    for binding in GITHUB_CLIENT_SECRET_ARN=GitHubClientSecretArn \
        PASETO_SIGNING_KEY_SECRET_ARN=PasetoSigningKeySecretArn; do
        variable="${binding%%=*}"
        [ -z "${!variable}" ] || continue
        parameter="${binding#*=}"
        value="$(jq -r --arg key "$parameter" \
            '.[] | select(.ParameterKey == $key) | .ParameterValue // empty' \
            2>/dev/null <<<"$stack_parameters")" ||
            fail "could not parse authentication secret ARN references from stack $STACK_NAME"
        printf -v "$variable" '%s' "$value"
    done
}

validate_github_browser_configuration() {
    local callback_pattern='^https://[a-zA-Z0-9.-]+(:[0-9]{1,5})?/auth/github/callback$'
    local origin='https://[a-z0-9.-]+(:[0-9]{1,5})?'
    [[ -z "$OPERATIONS_BROWSER_ORIGINS" || "$OPERATIONS_BROWSER_ORIGINS" =~ ^$origin(,$origin)*$ ]] ||
        fail "OPERATIONS_BROWSER_ORIGINS must be comma-separated HTTPS origins without paths or wildcards"

    if [ -z "$GITHUB_OAUTH_CALLBACK_URL" ] && [ -z "$GITHUB_BROWSER_REDIRECT_URIS" ]; then return; fi
    [[ "$GITHUB_OAUTH_CALLBACK_URL" =~ $callback_pattern ]] ||
        fail "GITHUB_OAUTH_CALLBACK_URL must be the HTTPS Operations /auth/github/callback URL"
    need_command jq
    GITHUB_BROWSER_REDIRECT_URIS="$(jq -cse '
        def valid_authority:
            [capture("^https://(?<host>[A-Za-z0-9.-]+|\\[[A-Fa-f0-9:.]+\\])(?::(?<port>[0-9]+))?(?:[/?]|$)")]
            | any((.host | length <= 254) and ((.port // "0" | tonumber) <= 65535));
        # Match decoded query names while keeping the registered URL unchanged.
        def decode_query_name:
            gsub("%(?<hex>[0-9A-Fa-f]{2})";
                (.hex | ascii_downcase | explode | map(if . <= 57 then . - 48 else . - 87 end))
                | [.[0] * 16 + .[1]] | implode);
        def valid_query_names:
            split("?")[1:] | join("?") | split("&") |
            all(.[];
                (split("=")[0] // "") |
                (test("%(?![0-9A-Fa-f]{2})") | not) and
                (decode_query_name | IN("code", "state", "error") | not));
        select(length == 1) | .[0] |
        select(type == "array" and length >= 1 and length <= 16) |
        select(all(.[]; type == "string" and length <= 2048 and test("\\Ahttps://[!-~]+\\z") and
            (contains("\"") or contains("\\") or contains("#") | not) and
            valid_authority and valid_query_names))
    ' <<<"$GITHUB_BROWSER_REDIRECT_URIS" 2>/dev/null)" ||
        fail "GITHUB_BROWSER_REDIRECT_URIS must be a JSON array of 1–16 HTTPS callback URLs up to 2048 bytes each, with no user info, fragments, or reserved query names (code, state, error)"
}

load_development_function_ids() {
    local output_counts seat_output_count authentication_output_count
    output_counts="$(aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query "Stacks[0].Outputs.[length([?OutputKey=='SeatReservationProcessorName' || OutputKey=='SeatReservationCompletionProcessorName']), length([?OutputKey=='AuthenticationFunctionName'])]" \
        --output text --profile "$PROFILE" --region "$REGION")" ||
        fail "could not resolve stack outputs for development sync"
    read -r seat_output_count authentication_output_count <<<"$output_counts"
    [ "$seat_output_count" = 2 ] ||
        fail "development sync requires a full deployment with both seat processors first"
    [ "$authentication_output_count" = 1 ] ||
        fail "development sync requires a full deployment with the Authentication Lambda first"
    DEVELOPMENT_RESOURCE_ARGS=(
        --resource-id IntakeFunction
        --resource-id QueryFunction
        --resource-id TigerBeetleProcessor
        --resource-id TigerBeetleCompletionProcessor
        --resource-id SeatReservationProcessor
        --resource-id SeatReservationCompletionProcessor
        --resource-id AuthenticationFunction
    )
}

clear_aws_credentials() {
    unset AWS_ACCESS_KEY_ID
    unset AWS_SECRET_ACCESS_KEY
    unset AWS_SESSION_TOKEN
    unset AWS_SECURITY_TOKEN
    unset AWS_CREDENTIAL_EXPIRATION
}

prepare_aws_sso_session() {
    local profile="$1"

    clear_aws_credentials
    unset AWS_DEFAULT_PROFILE
    AWS_PROFILE="$profile"
    export AWS_PROFILE

    printf '==> Obtaining fresh AWS SSO token for profile %s\n' "$profile"
    aws sso login --profile "$profile" ||
        fail "AWS SSO login failed for profile $profile"
}

ensure_stack_not_in_progress() {
    local stack_status

    if ! stack_status="$(aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query 'Stacks[0].StackStatus' \
        --output text \
        --profile "$PROFILE" \
        --region "$REGION" \
        2>&1)"
    then
        case "$stack_status" in
            *"does not exist"*)
                [ "$DEV" -eq 0 ] ||
                    fail "development code sync requires an existing stack; run a full deployment first"
                return 0
                ;;
            *) fail "could not inspect CloudFormation stack $STACK_NAME before deployment" ;;
        esac
    fi

    case "$stack_status" in
        *_IN_PROGRESS)
            fail "stack $STACK_NAME is $stack_status; wait for the active operation to reach a terminal state before retrying"
            ;;
    esac
}

validate_existing_intake_name() {
    local requested_name="$1"
    local physical_name

    if physical_name="$(
        aws cloudformation describe-stack-resource \
            --stack-name "$STACK_NAME" \
            --logical-resource-id IntakeFunction \
            --query StackResourceDetail.PhysicalResourceId \
            --output text \
            --region "$REGION" \
            2>&1
    )"
    then
        case "$physical_name" in
            "" | None)
                fail "stack $STACK_NAME returned no physical IntakeFunction name"
                ;;
        esac
        if [ "$physical_name" != "$requested_name" ]; then
            fail "existing IntakeFunction is $physical_name; set INTAKE_FUNCTION_NAME=$physical_name to update it in place"
        fi
        printf '==> Existing IntakeFunction name matches: %s\n' "$physical_name"
        return 0
    fi

    case "$physical_name" in
        *"does not exist"*)
            printf '==> Stack %s does not exist; ready for first deployment\n' \
                "$STACK_NAME"
            ;;
        *) fail "could not inspect IntakeFunction in stack $STACK_NAME" ;;
    esac
}

validate_wireguard_ami_id() {
    [[ "$1" =~ ^ami-([0-9a-f]{8}|[0-9a-f]{17})$ ]] ||
        fail "WireGuard AMI must be a concrete AMI ID; use ./wireguard-gateway-setup.sh --wireguard-ami-id with the current gateway instance ImageId"
}

load_preserved_wireguard_parameters() {
    local stack_parameters line parameter_key parameter_value
    local enable_wireguard_gateway=false
    local retain_cleanup_resources=false

    DEPLOYMENT_PARAMETER_OVERRIDES=()
    if ! stack_parameters="$(aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query "Stacks[0].Parameters[?ParameterKey=='EnableWireGuardGateway' || ParameterKey=='RetainTigerBeetleProcessorVpcCleanupResources' || ParameterKey=='VpcId' || ParameterKey=='GatewayPublicSubnetId' || ParameterKey=='LambdaSubnetId' || ParameterKey=='LambdaRouteTableId' || ParameterKey=='LambdaSubnetCidr' || ParameterKey=='WireGuardPrivateKeyParameterName' || ParameterKey=='WireGuardPrivateKeyParameterVersion' || ParameterKey=='WireGuardGatewayPublicKey' || ParameterKey=='WireGuardWorkstationPublicKey' || ParameterKey=='WireGuardAmiId' || ParameterKey=='WireGuardInstanceType'].join('|', [ParameterKey,ParameterValue])" \
        --output text \
        --profile "$PROFILE" \
        --region "$REGION" \
        2>&1)"
    then
        case "$stack_parameters" in
            *"does not exist"*)
                DEPLOYMENT_PARAMETER_OVERRIDES=(
                    "EnableWireGuardGateway=false"
                    "RetainTigerBeetleProcessorVpcCleanupResources=false"
                )
                return 0
                ;;
            *) fail "could not inspect prior WireGuard deployment state" ;;
        esac
    fi

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
            *'|'*)
                parameter_key="${line%%|*}"
                parameter_value="${line#*|}"
                ;;
            *)
                IFS=$'\t' read -r parameter_key parameter_value <<<"$line"
                ;;
        esac
        case "$parameter_key" in
            EnableWireGuardGateway)
                enable_wireguard_gateway="$parameter_value"
                ;;
            RetainTigerBeetleProcessorVpcCleanupResources)
                retain_cleanup_resources="$parameter_value"
                ;;
            VpcId | GatewayPublicSubnetId | LambdaSubnetId | \
                LambdaRouteTableId | LambdaSubnetCidr | \
                WireGuardPrivateKeyParameterName | \
                WireGuardPrivateKeyParameterVersion | \
                WireGuardGatewayPublicKey | WireGuardWorkstationPublicKey | \
                WireGuardAmiId | WireGuardInstanceType)
                ;;
            *) fail "stack returned an unexpected WireGuard parameter: $parameter_key" ;;
        esac
        if [ "$parameter_key" = WireGuardAmiId ] && [ -n "$parameter_value" ]; then
            validate_wireguard_ami_id "$parameter_value"
        fi
        # Omitting an empty value on update preserves that exact prior value and
        # avoids relying on SAM's shorthand parser to encode an empty string.
        if [ -n "$parameter_value" ]; then
            DEPLOYMENT_PARAMETER_OVERRIDES+=("$parameter_key=$parameter_value")
        fi
    # AWS CLI's text formatter separates a projected list of scalar strings
    # with tabs on one line. Accept newlines as well so mocked and captured
    # output use the same record parser.
    done <<<"${stack_parameters//$'\t'/$'\n'}"

    case "$enable_wireguard_gateway" in
        true | false) ;;
        *) fail "stack returned an invalid EnableWireGuardGateway value" ;;
    esac
    case "$retain_cleanup_resources" in
        true | false) ;;
        *) fail "stack returned an invalid RetainTigerBeetleProcessorVpcCleanupResources value" ;;
    esac

    if [ "$enable_wireguard_gateway" = false ] &&
        [ "$retain_cleanup_resources" = true ]
    then
        fail "stack $STACK_NAME is midway through retained WireGuard cleanup; run ./wireguard-gateway-setup.sh --disable to complete it"
    fi
}

preserve_wireguard_state() {
    local phase="$1"

    case "$phase" in
        plan)
            if [ "$DRY_RUN" -eq 0 ]; then
                load_preserved_wireguard_parameters
            else
                DEPLOYMENT_PARAMETER_OVERRIDES=(
                    "EnableWireGuardGateway=false"
                    "RetainTigerBeetleProcessorVpcCleanupResources=false"
                )
            fi
            ;;
        deploy) deploy_stack_phase "Deploying stack" ;;
        teardown) teardown_preserved_wireguard ;;
        outputs | cleanup) ;;
        *) fail "unknown deployment-controller phase: $phase" ;;
    esac
}

invoke_deployment_controller() {
    local phase="$1"

    declare -F "$DEPLOYMENT_CONTROLLER" >/dev/null ||
        fail "deployment controller is not defined: $DEPLOYMENT_CONTROLLER"
    "$DEPLOYMENT_CONTROLLER" "$phase"
}

build_sam_parameter_overrides() {
    SAM_PARAMETER_OVERRIDES=(
        "IntakeFunctionName=$INTAKE_FUNCTION_NAME"
        "QueryFunctionName=$QUERY_FUNCTION_NAME"
        "SubmissionThrottlingRateLimit=$SUBMISSION_THROTTLING_RATE_LIMIT"
        "SubmissionThrottlingBurstLimit=$SUBMISSION_THROTTLING_BURST_LIMIT"
        "QueryThrottlingRateLimit=$QUERY_THROTTLING_RATE_LIMIT"
        "QueryThrottlingBurstLimit=$QUERY_THROTTLING_BURST_LIMIT"
        "TigerBeetleProcessorName=$TIGER_BEETLE_PROCESSOR_NAME"
        "TigerBeetleCompletionProcessorName=$TIGER_BEETLE_COMPLETION_PROCESSOR_NAME"
        "SeatReservationProcessorName=$SEAT_RESERVATION_PROCESSOR_NAME"
        "SeatReservationCompletionProcessorName=$SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME"
        "TigerBeetleClusterId=$TIGERBEETLE_CLUSTER_ID"
        "TigerBeetleAddresses=$TIGERBEETLE_ADDRESSES"
        "LambdaPrincipal=$LAMBDA_PRINCIPAL"
        "PasetoPublicKey=$PASETO_PUBLIC_KEY"
        "GitHubClientId=$GITHUB_CLIENT_ID"
        "GitHubClientSecretArn=$GITHUB_CLIENT_SECRET_ARN"
        "PasetoSigningKeySecretArn=$PASETO_SIGNING_KEY_SECRET_ARN"
    )
    if [ -n "$GITHUB_OAUTH_CALLBACK_URL" ]; then
        # Make SAM consume the full value even if a callback query contains ParameterKey=.
        # Keep the replacement in a variable so Bash 3.2 emits one backslash.
        local escaped_apostrophe="\\'"
        local redirect_uris="${GITHUB_BROWSER_REDIRECT_URIS//\'/$escaped_apostrophe}"
        SAM_PARAMETER_OVERRIDES+=(
            "GitHubOAuthCallbackUrl=$GITHUB_OAUTH_CALLBACK_URL"
            "ParameterKey=GitHubBrowserRedirectUris,ParameterValue='$redirect_uris'"
        )
    fi
    if [ -n "$OPERATIONS_BROWSER_ORIGINS" ]; then
        SAM_PARAMETER_OVERRIDES+=("OperationsBrowserOrigins=$OPERATIONS_BROWSER_ORIGINS")
    fi
    if [ -n "$EXISTING_LEDGER_COUNTER_TABLE_NAME" ]; then
        SAM_PARAMETER_OVERRIDES+=("ExistingLedgerCounterTableName=$EXISTING_LEDGER_COUNTER_TABLE_NAME")
    fi
    SAM_PARAMETER_OVERRIDES+=("LedgerCounterId=$LEDGER_COUNTER_ID")
    # Bash 3.2 treats an empty array expansion as unset under nounset.
    if [ "${#DEPLOYMENT_PARAMETER_OVERRIDES[@]}" -gt 0 ]; then
        SAM_PARAMETER_OVERRIDES+=("${DEPLOYMENT_PARAMETER_OVERRIDES[@]}")
    fi
}

load_preserved_allocator_binding() {
    local stack_json binding owned_table
    PRESERVED_COUNTER_TABLE=''
    PRESERVED_COUNTER_ID=''
    PRESERVED_COUNTER_REFERENCE=''
    DEPLOYMENT_WAITER=stack-update-complete
    stack_json="$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" \
        --output json --profile "$PROFILE" --region "$REGION" 2>&1)" || {
        case "$stack_json" in
            *"(ValidationError)"*"Stack with id $STACK_NAME does not exist"*)
                DEPLOYMENT_WAITER=stack-create-complete
                return 0
                ;;
            *) fail "could not inspect the established allocator binding" ;;
        esac
    }
    jq -e '(.Stacks | type == "array" and length == 1) and
        (.Stacks[0].Outputs | type == "array") and
        (.Stacks[0].Parameters | type == "array")' <<<"$stack_json" >/dev/null ||
        fail "ambiguous stack inspection; nothing executed"
    case "$(jq -r '.Stacks[0].StackStatus' <<<"$stack_json")" in
        REVIEW_IN_PROGRESS) DEPLOYMENT_WAITER=stack-create-complete ;;
        *_IN_PROGRESS) fail "stack $STACK_NAME has an active lifecycle operation; wait before retrying" ;;
        CREATE_COMPLETE | UPDATE_COMPLETE | UPDATE_ROLLBACK_COMPLETE | IMPORT_COMPLETE | IMPORT_ROLLBACK_COMPLETE) ;;
        *) fail "stack $STACK_NAME is not ready for deployment" ;;
    esac
    binding="$(jq -ce '
        .Stacks[0] |
        def output($key): [.Outputs[]? | select(.OutputKey == $key) | .OutputValue];
        def parameter($key): [.Parameters[]? | select(.ParameterKey == $key) | .ParameterValue];
        output("LedgerCounterTableName") as $tables |
        output("LedgerCounterId") as $ids |
        parameter("LedgerCounterId") as $configured |
        parameter("ExistingLedgerCounterTableName") as $references |
        if ($tables | length) == 0 and ($ids | length) == 0 and
           ($configured | length) == 0 and ($references | length) == 0 and
           (output("SeatReservationProcessorName") | length) == 0 then
            {table: "", id: "", reference: ""}
        elif ($tables | length) == 1 and ($ids | length) <= 1 and
             ($configured | length) <= 1 and ($references | length) <= 1 then
            {table: $tables[0],
             id: (if ($ids | length) == 0 then "global" else $ids[0] end),
             reference: (if ($references | length) == 0 then "" else $references[0] end)} |
            select(.id == (if ($configured | length) == 0 then "global" else $configured[0] end)) |
            select(.table | type == "string" and test("^[A-Za-z0-9_.-]{3,255}$")) |
            select(.id | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$")) |
            select(.reference == "" or .reference == .table)
        else empty end
    ' <<<"$stack_json")" || fail "invalid or incomplete established allocator binding"
    PRESERVED_COUNTER_TABLE="$(jq -r '.table' <<<"$binding")"
    PRESERVED_COUNTER_ID="$(jq -r '.id' <<<"$binding")"
    PRESERVED_COUNTER_REFERENCE="$(jq -r '.reference' <<<"$binding")"
    [ -n "$PRESERVED_COUNTER_TABLE" ] || return 0
    if [ "$SAM_ONLY" -eq 1 ]; then
        LEDGER_COUNTER_ID="$PRESERVED_COUNTER_ID"
    else
        [ "$LEDGER_COUNTER_ID" = "$PRESERVED_COUNTER_ID" ] ||
            fail "refusing to change the established counter ID; another initialized ID is a different allocator"
        [ -z "$EXISTING_LEDGER_COUNTER_TABLE_NAME" ] ||
            [ "$EXISTING_LEDGER_COUNTER_TABLE_NAME" = "$PRESERVED_COUNTER_REFERENCE" ] ||
            fail "refusing to change the established counter table ownership or physical binding"
    fi
    if [ -z "$PRESERVED_COUNTER_REFERENCE" ]; then
        owned_table="$(aws cloudformation describe-stack-resource --stack-name "$STACK_NAME" \
            --logical-resource-id LedgerCounterTable \
            --query StackResourceDetail.PhysicalResourceId --output text \
            --profile "$PROFILE" --region "$REGION")" ||
            fail "could not verify the owned counter table identity"
        [ "$owned_table" = "$PRESERVED_COUNTER_TABLE" ] ||
            fail "owned counter table does not match the established allocator"
    fi
}

verify_deployment_counter() {
    # The shared CLI owns consistent reads, record validation and absent-only init.
    # Always select explicitly so inherited utility settings cannot redirect a read.
    ./ledger-counter.sh --profile "$PROFILE" --region "$REGION" \
        --stack-name "$STACK_NAME" --counter-id "$LEDGER_COUNTER_ID" read ||
        fail "selected allocator setup is missing, corrupt, or unavailable; deployment never initializes or repairs it; see the deployment guide for explicit first-time setup of a new binding"
}

inspect_deployment_template() {
    local changeset_id="$1" proposed_template
    proposed_template="$(aws cloudformation get-template --stack-name "$STACK_NAME" \
        --change-set-name "$changeset_id" --template-stage Processed --output json \
        --profile "$PROFILE" --region "$REGION")" ||
        fail "could not inspect the processed change-set template; nothing executed"
    jq -e '
        .TemplateBody | if type == "string" then fromjson else . end |
        def binding: {"Fn::If": ["OwnLedgerCounterTable",
            {"Ref": "LedgerCounterTable"}, {"Ref": "ExistingLedgerCounterTableName"}]};
        def table($name; $attributes; $keys):
            .Resources[$name] | .Type == "AWS::DynamoDB::Table" and
            .Properties.AttributeDefinitions == $attributes and
            .Properties.KeySchema == $keys and .Properties.TableName == null;
        table("OperationsTable"; [{AttributeName:"id",AttributeType:"S"}];
            [{AttributeName:"id",KeyType:"HASH"}]) and
        table("SeatEventsTable";
            [{AttributeName:"tenant",AttributeType:"S"},{AttributeName:"event_id",AttributeType:"S"}];
            [{AttributeName:"tenant",KeyType:"HASH"},{AttributeName:"event_id",KeyType:"RANGE"}]) and
        table("LedgerCounterTable"; [{AttributeName:"counter_id",AttributeType:"S"}];
            [{AttributeName:"counter_id",KeyType:"HASH"}]) and
        .Resources.OperationsTable.Properties.TimeToLiveSpecification == {AttributeName:"expires_at",Enabled:true} and
        .Resources.SeatEventsTable.Properties.TimeToLiveSpecification == null and
        .Resources.LedgerCounterTable.Properties.TimeToLiveSpecification == null and
        .Resources.SeatEventsTable.Condition == null and
        .Resources.OperationsTable.Condition == null and
        .Resources.LedgerCounterTable.Condition == "OwnLedgerCounterTable" and
        .Conditions.OwnLedgerCounterTable == {"Fn::Equals":[{"Ref":"ExistingLedgerCounterTableName"},""]} and
        .Outputs.LedgerCounterTableName.Value == binding and
        .Outputs.LedgerCounterId.Value == {"Ref":"LedgerCounterId"} and
        .Resources.SeatReservationProcessor.Properties.Environment.Variables.LEDGER_COUNTER_TABLE_NAME == binding and
        .Resources.SeatReservationProcessor.Properties.Environment.Variables.LEDGER_COUNTER_ID == {"Ref":"LedgerCounterId"} and
        .Resources.SeatReservationProcessor.Properties.Environment.Variables.EVENTS_TABLE_NAME == {"Ref":"SeatEventsTable"} and
        .Resources.SeatReservationCompletionProcessor.Properties.Environment.Variables.EVENTS_TABLE_NAME == {"Ref":"SeatEventsTable"} and
        .Resources.SeatReservationCompletionProcessor.Properties.Environment.Variables.OPERATIONS_TABLE_NAME == {"Ref":"OperationsTable"}
    ' <<<"$proposed_template" >/dev/null ||
        fail "refusing changed table schemas or allocator wiring in the proposed template; nothing executed"
}

inspect_deployment_changeset() {
    local changeset_id="$1" page next_token='' seen_tokens=$'\n'
    local expected_reference="$EXISTING_LEDGER_COUNTER_TABLE_NAME"
    local pagination=(--no-paginate)
    if [ -n "$PRESERVED_COUNTER_TABLE" ]; then
        expected_reference="$PRESERVED_COUNTER_REFERENCE"
    fi

    while :; do
        page="$(aws cloudformation describe-change-set \
            --change-set-name "$changeset_id" --stack-name "$STACK_NAME" \
            "${pagination[@]}" --output json \
            --profile "$PROFILE" --region "$REGION")" ||
            fail "could not inspect the proposed change set; nothing executed"
        jq -e --arg id "$changeset_id" --arg stack "$STACK_NAME" \
            --arg counter_id "$LEDGER_COUNTER_ID" \
            --arg reference "$expected_reference" '
            .ChangeSetId == $id and .StackName == $stack and
            .Status == "CREATE_COMPLETE" and .ExecutionStatus == "AVAILABLE" and
            ([.Parameters[] | select(.ParameterKey == "LedgerCounterId") | .ParameterValue] == [$counter_id]) and
            ([.Parameters[] | select(.ParameterKey == "ExistingLedgerCounterTableName") | .ParameterValue] == [$reference]) and
            (.Changes | type == "array") and
            all(.Changes[];
                .Type == "Resource" and (.ResourceChange | type == "object") and
                (.ResourceChange | if .ResourceType == "AWS::DynamoDB::Table" then
                    .Action == "Add" or
                    (.Action == "Modify" and .Replacement == "False" and
                     (.Details | type == "array" and length > 0) and
                     all(.Details[];
                         .Target.RequiresRecreation == "Never" and
                         (.Target.Attribute == "Tags" or
                          (.Target.Attribute == "Properties" and
                           (.Target.Name | IN("BillingMode", "ProvisionedThroughput",
                             "PointInTimeRecoverySpecification", "SSESpecification",
                             "TableClass", "DeletionProtectionEnabled", "Tags"))))))
                else
                    (.ResourceType | type == "string") and
                    (.Action | IN("Add", "Modify", "Remove"))
                end)) and
            (.NextToken == null or (.NextToken | type == "string" and length > 0))
        ' <<<"$page" >/dev/null ||
            fail "refusing unsafe or ambiguous change set: table removal, replacement, or schema change; nothing executed"
        if [ "$SAM_ONLY" -eq 1 ]; then
            jq -e 'all(.Changes[].ResourceChange.ResourceType;
                IN("AWS::Lambda::Version", "AWS::Lambda::Alias",
                   "AWS::Lambda::LayerVersion", "AWS::CloudFormation::Stack") | not)
            ' <<<"$page" >/dev/null ||
                fail "--sam cannot apply a change set that modifies Lambda releases or nested stacks"
        fi
        next_token="$(jq -r '.NextToken // empty' <<<"$page")" ||
            fail "could not read change-set pagination"
        [ -n "$next_token" ] || break
        case "$seen_tokens" in
            *$'\n'"$next_token"$'\n'*) fail "repeated change-set pagination token; nothing executed" ;;
        esac
        seen_tokens+="$next_token"$'\n'
        pagination=(--no-paginate --next-token "$next_token")
    done
}

prepare_sam_changeset() {
    local template="$1" sam_output
    shift

    SAM_CHANGESET_ID=''
    set -- --template-file "$template" \
        --stack-name "$STACK_NAME" --region "$REGION" --profile "$PROFILE" \
        --capabilities CAPABILITY_IAM --resolve-s3 --use-json \
        --no-confirm-changeset --no-execute-changeset --no-fail-on-empty-changeset \
        --no-progressbar "$@"
    if [ "${#SAM_PARAMETER_OVERRIDES[@]}" -gt 0 ]; then
        set -- "$@" --parameter-overrides "${SAM_PARAMETER_OVERRIDES[@]}"
    fi
    sam_output="$(sam deploy "$@" 2>&1)" ||
        fail "SAM could not prepare a change set: $sam_output"
    printf '%s\n' "$sam_output"
    # Use SAM's returned ARN, never a name/latest-change-set lookup that can race.
    SAM_CHANGESET_ID="$(sed -n 's/^Changeset created successfully\. \(arn:[^[:space:]]*:changeSet\/[^[:space:]]*\)$/\1/p' <<<"$sam_output")"
    if [ -z "$SAM_CHANGESET_ID" ]; then
        case $'\n'"$sam_output"$'\n' in
            *$'\n'"No changes to deploy. Stack $STACK_NAME is up to date"$'\n'*) return 0 ;;
            *) fail "SAM returned no unambiguous change-set ID; nothing executed" ;;
        esac
    fi
    [[ "$SAM_CHANGESET_ID" != *[[:space:]]* ]] ||
        fail "SAM returned multiple change-set IDs; nothing executed"
    inspect_deployment_changeset "$SAM_CHANGESET_ID"
    inspect_deployment_template "$SAM_CHANGESET_ID"
}

execute_sam_changeset() {
    aws cloudformation execute-change-set --change-set-name "$SAM_CHANGESET_ID" \
        --stack-name "$STACK_NAME" --profile "$PROFILE" --region "$REGION" ||
        fail "could not execute the inspected change set"
    aws cloudformation wait "$DEPLOYMENT_WAITER" --stack-name "$STACK_NAME" \
        --profile "$PROFILE" --region "$REGION" ||
        fail "the inspected change set did not reach a successful terminal state"
}

deploy_stack_phase() {
    local phase_description="$1"

    need_command jq
    build_sam_parameter_overrides
    load_preserved_allocator_binding
    if [ -n "$PRESERVED_COUNTER_TABLE" ]; then
        verify_deployment_counter
    fi
    DEPLOYMENT_ERROR_PHASE="$phase_description"
    printf '==> %s for stack %s in %s\n' \
        "$phase_description" "$STACK_NAME" "$REGION"
    prepare_sam_changeset template.yaml
    if [ -z "$SAM_CHANGESET_ID" ]; then
        [ -n "$PRESERVED_COUNTER_TABLE" ] || fail "stack exposes no allocator binding"
        printf '==> Empty infrastructure change set; this does not establish Lambda code equality.\n'
        return 0
    fi
    execute_sam_changeset
    load_preserved_allocator_binding
    [ -n "$PRESERVED_COUNTER_TABLE" ] || fail "deployed stack exposes no allocator binding"
    verify_deployment_counter
}

deployed_sam_artifacts() {
    jq -ce '
        .Resources | with_entries(select(.value.Type == "AWS::Lambda::Function") |
            .value = (.value.Properties.Code |
                if (.S3Bucket | type == "string" and length > 0) and
                   (.S3Key | type == "string" and length > 0) and
                   (.S3ObjectVersion | . == null or (type == "string" and length > 0))
                then {Bucket:.S3Bucket, Key:.S3Key, Version:.S3ObjectVersion} |
                    with_entries(select(.value != null))
                else error("expected a deployed S3 code package") end)) |
        select(length > 0)
    ' <<<"$1"
}

render_sam_template() {
    local template="$1" artifacts="$2" artifact_lines
    artifact_lines="$(jq -r 'to_entries[] | .key + "\t" + (.value | tojson)' <<<"$artifacts")" ||
        fail "could not format deployed Lambda artifacts"

    # Rewrite the Lambda CodeUri slots in the repository's block YAML layout.
    # SAM parses the resulting template and resolves all other YAML content.
    SAM_LAMBDA_ARTIFACTS="$artifact_lines" awk '
        BEGIN {
            count = split(ENVIRON["SAM_LAMBDA_ARTIFACTS"], lines, "\n")
            for (i = 1; i <= count; i++) {
                separator = index(lines[i], "\t")
                artifact[substr(lines[i], 1, separator - 1)] = substr(lines[i], separator + 1)
            }
        }
        /^[^[:space:]#]/ {
            in_resources = ($0 ~ /^Resources:[[:space:]]*(#.*)?$/)
            resource = ""
        }
        in_resources && /^  [[:alpha:]][[:alnum:]]*:/ {
            resource = $1
            sub(/:.*/, "", resource)
        }
        in_resources && /^    Type:[[:space:]]+AWS::Serverless::Function[[:space:]]*(#.*)?$/ {
            if (!(resource in artifact)) exit 1
            function_declaration[resource]++
        }
        in_resources && (resource in artifact) && /^      CodeUri:/ {
            if ($0 !~ /^      CodeUri:[[:space:]]+[^[:space:]#]/ || rewritten[resource]++) exit 1
            print "      CodeUri: " artifact[resource]
            next
        }
        { print }
        END {
            for (resource in artifact) {
                if (function_declaration[resource] != 1 || rewritten[resource] != 1) exit 1
            }
        }
    ' template.yaml >"$template" ||
        fail "--sam requires matching deployed Lambda artifacts and a single-line CodeUri for each function"
}

package_sam_update_template() {
    local template="$1" artifacts="$2" config="$3" bucket
    bucket="$(jq -er 'to_entries[0].value.Bucket' <<<"$artifacts")" ||
        fail "could not resolve the deployed SAM artifact bucket"
    sam package --template-file "$template" --s3-bucket "$bucket" \
        --output-template-file "$template.json" --use-json --no-progressbar \
        --profile "$PROFILE" --region "$REGION" --config-file "$config" >/dev/null ||
        fail "could not prepare the JSON SAM template"
    jq -e --argjson artifacts "$artifacts" '
        .Resources | with_entries(
            select(.value.Type | IN("AWS::Serverless::Function", "AWS::Lambda::Function")) |
            .value = .value.Properties.CodeUri
        ) == $artifacts
    ' "$template.json" >/dev/null || fail "the SAM template does not match the deployed Lambda artifacts"
}

write_sam_update_config() {
    local template="$1" deployed_template="$2" config="$3"
    local deployed_parameters explicit_overrides='{}' mapping parameter variable

    deployed_parameters="$(jq -ce '.Parameters // {}' <<<"$deployed_template")" ||
        fail "could not read deployed template parameters"
    for mapping in SubmissionThrottlingRateLimit=SUBMISSION_THROTTLING_RATE_LIMIT \
        SubmissionThrottlingBurstLimit=SUBMISSION_THROTTLING_BURST_LIMIT \
        QueryThrottlingRateLimit=QUERY_THROTTLING_RATE_LIMIT QueryThrottlingBurstLimit=QUERY_THROTTLING_BURST_LIMIT; do
        parameter="${mapping%%=*}"
        variable="${mapping#*=}"
        if [[ "$SAM_ROUTE_OVERRIDES" == *" $variable "* ]]; then
            explicit_overrides="$(jq -c --arg key "$parameter" --arg value "${!variable}" \
                '.[$key] = $value' <<<"$explicit_overrides")" ||
                fail "could not prepare the override for $parameter"
        fi
    done

    # SAM unquotes config values once. Protect literal quotes and backslash escapes.
    jq -e --argjson deployed "$deployed_parameters" --argjson overrides "$explicit_overrides" '
            def input: if type == "array" then map(tostring) | join(",") else tostring end;
            def comparable($type):
                if $type == "Number" then . as $value | tonumber? // $value else input end;
            def sam_literal: "\u0027" + gsub("\\\\(?=[ \"\u0027])"; "\\\\") + "\u0027";
            (.Parameters // {}) | with_entries(
                .key as $key | .value.Type as $type |
                select(($deployed | has($key)) and .value.Default != null) |
                select($deployed[$key].Default == null or
                    (.value.Default | comparable($type)) != ($deployed[$key].Default | comparable($type))) |
                .value = (.value.Default | input)
            ) + $overrides |
            {version:0.1, default:{deploy:{parameters:{parameter_overrides:map_values(sam_literal)}}}}
        ' "$template" >"$config" || fail "could not prepare SAM template parameter updates"
}

run_sam_update() (
    umask 077
    local template deployed_template artifacts config

    need_command aws
    need_command sam
    need_command jq
    validate_route_throttles
    prepare_aws_sso_session "$PROFILE"
    load_preserved_allocator_binding
    [ "$DEPLOYMENT_WAITER" = stack-update-complete ] && [ -n "$PRESERVED_COUNTER_TABLE" ] ||
        fail "--sam requires an existing stack with a deployed allocator binding"

    deployed_template="$(aws cloudformation get-template --stack-name "$STACK_NAME" \
        --template-stage Processed --profile "$PROFILE" --region "$REGION" --output json |
        jq -ce '.TemplateBody | if type == "string" then fromjson else . end | objects')" ||
        fail "could not read the deployed template"
    artifacts="$(deployed_sam_artifacts "$deployed_template")" ||
        fail "could not resolve deployed Lambda artifacts"

    # Keep the temporary template next to its source so relative references resolve.
    template="$(mktemp "$PWD/.sam-template.XXXXXX")" || fail "could not stage template.yaml"
    config="$template.config.yaml"
    trap 'rm -f -- "$template" "$template.json" "$config"' EXIT
    printf 'version: 0.1\n' >"$config"
    render_sam_template "$template" "$artifacts"
    package_sam_update_template "$template" "$artifacts" "$config"
    write_sam_update_config "$template.json" "$deployed_template" "$config"
    printf '==> Preparing SAM template update for stack %s in %s\n' "$STACK_NAME" "$REGION"
    SAM_PARAMETER_OVERRIDES=()
    prepare_sam_changeset "$template.json" --config-file "$config"
    [ -n "$SAM_CHANGESET_ID" ] || return 0
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '==> SAM dry run complete. Change set is ready for inspection.\n'
        return 0
    fi
    DEPLOYMENT_STARTED=1
    DEPLOYMENT_ERROR_PHASE="SAM template update"
    execute_sam_changeset
    printf '==> SAM template update complete.\n'
)

report_cloudformation_outcome() {
    local local_phase="$1"
    local stack_status

    if ! stack_status="$(aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query 'Stacks[0].StackStatus' \
        --output text \
        --profile "$PROFILE" \
        --region "$REGION" \
        2>/dev/null)"
    then
        printf 'error: local %s failed; CloudFormation status could not be resolved\n' \
            "$local_phase" >&2
        return 0
    fi

    case "$stack_status" in
        *_IN_PROGRESS)
            printf 'error: local %s failed while CloudFormation continues in %s; do not start another deployment\n' \
                "$local_phase" "$stack_status" >&2
            ;;
        CREATE_COMPLETE | UPDATE_COMPLETE | IMPORT_COMPLETE)
            printf 'error: CloudFormation reached %s, but local %s failed\n' \
                "$stack_status" "$local_phase" >&2
            ;;
        *FAILED | *ROLLBACK_COMPLETE | *ROLLBACK_FAILED)
            printf 'error: CloudFormation reached terminal failure state %s during local %s\n' \
                "$stack_status" "$local_phase" >&2
            ;;
        *)
            printf 'error: local %s failed; CloudFormation is %s\n' \
                "$local_phase" "$stack_status" >&2
            ;;
    esac
}

deployment_error_handler() {
    local exit_status="$?"

    trap - ERR
    report_cloudformation_outcome "$DEPLOYMENT_ERROR_PHASE"
    exit "$exit_status"
}

deployment_cleanup() {
    [ "$DEV" -eq 0 ] || return 0
    invoke_deployment_controller cleanup || true
    [ "$CLEANUP" -eq 0 ] || return 0
    rm -rf -- "${CACHE_DIR:-.zig-cache-deploy}" \
        "${GLOBAL_CACHE_DIR:-.zig-global-cache-deploy}"
}

deploy_stack_and_resolve_controller_outputs() {
    DEPLOYMENT_STARTED=1
    set +e
    invoke_deployment_controller deploy
    DEPLOYMENT_EXIT_STATUS=$?
    set -e
    if [ "$DEPLOYMENT_EXIT_STATUS" -ne 0 ]; then
        report_cloudformation_outcome "$DEPLOYMENT_ERROR_PHASE"
        return "$DEPLOYMENT_EXIT_STATUS"
    fi
    DEPLOYMENT_ERROR_PHASE="post-deployment checks"
    trap deployment_error_handler ERR

    printf '==> Stack status\n'
    aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query 'Stacks[0].StackStatus' \
        --output text \
        --region "$REGION"

    validate_deployed_function_names
    invoke_deployment_controller outputs
}

validate_deployed_function_names() {
    local stack_outputs line output_key output_value
    local deployed_intake_name="" deployed_query_name=""
    local deployed_tiger_beetle_processor_name="" deployed_tiger_beetle_completion_processor_name=""
    local deployed_seat_processor_name="" deployed_seat_completion_processor_name=""
    local deployed_authentication_name=""

    stack_outputs="$(aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query "Stacks[0].Outputs[?OutputKey=='IntakeFunctionName' || OutputKey=='QueryFunctionName' || OutputKey=='TigerBeetleProcessorName' || OutputKey=='TigerBeetleCompletionProcessorName' || OutputKey=='SeatReservationProcessorName' || OutputKey=='SeatReservationCompletionProcessorName' || OutputKey=='AuthenticationFunctionName'].join('|', [OutputKey,OutputValue])" \
        --output text \
        --profile "$PROFILE" \
        --region "$REGION")" ||
        fail "could not resolve deployed Lambda function-name outputs"

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        output_key="${line%%|*}"
        output_value="${line#*|}"
        case "$output_key" in
            IntakeFunctionName) deployed_intake_name="$output_value" ;;
            QueryFunctionName) deployed_query_name="$output_value" ;;
            TigerBeetleProcessorName) deployed_tiger_beetle_processor_name="$output_value" ;;
            TigerBeetleCompletionProcessorName) deployed_tiger_beetle_completion_processor_name="$output_value" ;;
            SeatReservationProcessorName) deployed_seat_processor_name="$output_value" ;;
            SeatReservationCompletionProcessorName) deployed_seat_completion_processor_name="$output_value" ;;
            AuthenticationFunctionName) deployed_authentication_name="$output_value" ;;
            *) fail "stack returned an unexpected Lambda function-name output" ;;
        esac
    done <<<"${stack_outputs//$'\t'/$'\n'}"

    [ "$deployed_intake_name" = "$INTAKE_FUNCTION_NAME" ] ||
        fail "stack output IntakeFunctionName does not match the requested name"
    [ "$deployed_query_name" = "$QUERY_FUNCTION_NAME" ] ||
        fail "stack output QueryFunctionName does not match the requested name"
    [ "$deployed_tiger_beetle_processor_name" = "$TIGER_BEETLE_PROCESSOR_NAME" ] ||
        fail "stack output TigerBeetleProcessorName does not match the requested name"
    [ "$deployed_tiger_beetle_completion_processor_name" = "$TIGER_BEETLE_COMPLETION_PROCESSOR_NAME" ] ||
        fail "stack output TigerBeetleCompletionProcessorName does not match the requested name"
    [ "$deployed_seat_processor_name" = "$SEAT_RESERVATION_PROCESSOR_NAME" ] ||
        fail "stack output SeatReservationProcessorName does not match the requested name"
    [ "$deployed_seat_completion_processor_name" = "$SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME" ] ||
        fail "stack output SeatReservationCompletionProcessorName does not match the requested name"
    [ -n "$deployed_authentication_name" ] ||
        fail "stack is missing AuthenticationFunctionName"
    printf '==> Deployed Lambda function names match requested values\n'
}

# Read by immutable ID after the initial name lookup. Only an explicit service
# not-found response means already complete; access/transport errors are unknown.
inspect_cleanup_stack() {
    local response
    if ! response="$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" \
        --output json --profile "$PROFILE" --region "$REGION" 2>&1)"
    then
        case "$response" in
            *"(ValidationError) when calling the DescribeStacks operation: Stack with id $STACK_NAME does not exist")
                return 1 ;;
            *) fail "could not inspect stack for cleanup; deletion is unverified: $response" ;;
        esac
    fi
    jq -e '.Stacks | type == "array" and length == 1 and
        (.[0] | (.StackId | type == "string" and startswith("arn:")) and
        (.StackStatus | type == "string") and (.Parameters | type == "array"))' \
        <<<"$response" >/dev/null || fail "malformed cleanup stack inspection; nothing deleted"
    CLEANUP_STACK_DESCRIPTION="$response"
}

teardown_preserved_wireguard() (
    local gateway_state retained_state
    gateway_state="$(jq -er '.Stacks[0].Parameters | map(select(.ParameterKey == "EnableWireGuardGateway")) |
        if length == 1 then .[0].ParameterValue else error("missing gateway state") end' \
        <<<"$CLEANUP_STACK_DESCRIPTION")" || fail "could not resolve cleanup gateway state"
    retained_state="$(jq -er '.Stacks[0].Parameters | map(select(.ParameterKey == "RetainTigerBeetleProcessorVpcCleanupResources")) |
        if length == 1 then .[0].ParameterValue else error("missing retained state") end' \
        <<<"$CLEANUP_STACK_DESCRIPTION")" || fail "could not resolve retained cleanup state"
    case "$gateway_state:$retained_state" in
        false:false) return 0 ;;
        true:false | true:true | false:true) ;;
        *) fail "unknown WireGuard cleanup state; nothing deleted" ;;
    esac

    # Reuse the same ownership preflight, detachment, version and ENI guards as
    # explicit gateway disable. No local artifacts or allocator setup are needed.
    source ./wireguard-gateway-setup.sh
    CLEANUP=1
    ENABLE_WIREGUARD_GATEWAY=0
    plan_wireguard_deployment
    TIGER_BEETLE_PROCESSOR_NAME="$(aws cloudformation describe-stack-resource \
        --stack-name "$STACK_NAME" --logical-resource-id TigerBeetleProcessor \
        --query StackResourceDetail.PhysicalResourceId --output text \
        --profile "$PROFILE" --region "$REGION")" || fail "could not resolve deployed TigerBeetle processor"
    [[ "$TIGER_BEETLE_PROCESSOR_NAME" =~ ^[A-Za-z0-9_-]+$ ]] ||
        fail "invalid deployed TigerBeetle processor name"
    preflight_planned_cleanup_ipv6_egress
    run_wireguard_deployment "$WIREGUARD_DEPLOYMENT_MODE"
)

update_wireguard_cleanup_state() {
    local retain_resources="$1" parameters update_output
    inspect_cleanup_stack || fail "stack disappeared during guarded WireGuard cleanup"
    parameters="$(jq -c --arg retain "$retain_resources" '.Stacks[0].Parameters | map(
        if .ParameterKey == "EnableWireGuardGateway" then {ParameterKey:.ParameterKey,ParameterValue:"false"}
        elif .ParameterKey == "RetainTigerBeetleProcessorVpcCleanupResources" then {ParameterKey:.ParameterKey,ParameterValue:$retain}
        else {ParameterKey:.ParameterKey,UsePreviousValue:true} end)' \
        <<<"$CLEANUP_STACK_DESCRIPTION")" || fail "could not preserve deployed parameters for teardown"
    if ! update_output="$(aws cloudformation update-stack --stack-name "$STACK_NAME" \
        --use-previous-template --parameters "$parameters" \
        --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND \
        --profile "$PROFILE" --region "$REGION" 2>&1)"
    then
        case "$update_output" in
            *"(ValidationError) when calling the UpdateStack operation: No updates are to be performed.") ;;
            *) fail "guarded WireGuard teardown update failed: $update_output" ;;
        esac
    else
        aws cloudformation wait stack-update-complete --stack-name "$STACK_NAME" \
            --profile "$PROFILE" --region "$REGION" ||
            fail "WireGuard teardown update did not complete; rerun --cleanup after the active operation finishes"
    fi
    inspect_cleanup_stack || fail "stack disappeared during WireGuard teardown verification"
    jq -e --arg retain "$retain_resources" '.Stacks[0] |
        (.StackStatus == "UPDATE_COMPLETE" or .StackStatus == "CREATE_COMPLETE") and
        ([.Parameters[] | select(.ParameterKey == "EnableWireGuardGateway") | .ParameterValue] == ["false"]) and
        ([.Parameters[] | select(.ParameterKey == "RetainTigerBeetleProcessorVpcCleanupResources") | .ParameterValue] == [$retain])' \
        <<<"$CLEANUP_STACK_DESCRIPTION" >/dev/null ||
        fail "WireGuard teardown state is unverified; dependent resources remain"
}

run_owned_resource_cleanup() {
    local stack_status resources
    need_command aws
    need_command jq
    printf '==> Cleanup permanently deletes owned Operations, Events, every counter in an owned table, and queued messages. Native state is unchanged.\n'
    prepare_aws_sso_session "$PROFILE"
    if ! inspect_cleanup_stack; then
        printf '==> Stack %s is already absent; no deletion attempted.\n' "$STACK_NAME"
        return 0
    fi
    STACK_NAME="$(jq -r '.Stacks[0].StackId' <<<"$CLEANUP_STACK_DESCRIPTION")"
    stack_status="$(jq -r '.Stacks[0].StackStatus' <<<"$CLEANUP_STACK_DESCRIPTION")"
    printf '==> Cleanup stack ID: %s (use this ID to resume verification after deletion).\n' "$STACK_NAME"
    case "$stack_status" in
        DELETE_IN_PROGRESS | DELETE_COMPLETE) ;;
        *_IN_PROGRESS) fail "stack is $stack_status; wait for the active operation to finish before retrying --cleanup" ;;
        CREATE_COMPLETE | CREATE_FAILED | ROLLBACK_COMPLETE | ROLLBACK_FAILED | \
            UPDATE_COMPLETE | UPDATE_FAILED | UPDATE_ROLLBACK_COMPLETE | UPDATE_ROLLBACK_FAILED | \
            IMPORT_COMPLETE | IMPORT_ROLLBACK_COMPLETE | IMPORT_ROLLBACK_FAILED | DELETE_FAILED)
            invoke_deployment_controller teardown
            # Recheck after prerequisites and before the irreversible delete.
            ensure_stack_not_in_progress
            aws cloudformation delete-stack --stack-name "$STACK_NAME" \
                --profile "$PROFILE" --region "$REGION" ||
                fail "stack deletion request failed; rerun --cleanup to inspect/resume"
            ;;
        *) fail "unknown stack status $stack_status; nothing deleted" ;;
    esac
    aws cloudformation wait stack-delete-complete --stack-name "$STACK_NAME" \
        --profile "$PROFILE" --region "$REGION" ||
        fail "stack deletion did not complete within the AWS waiter bound; resources may remain; inspect stack events and rerun --cleanup"
    # JSON output preserves AWS CLI pagination. DELETE_SKIPPED is not completion.
    resources="$(aws cloudformation list-stack-resources --stack-name "$STACK_NAME" \
        --output json --profile "$PROFILE" --region "$REGION")" ||
        fail "could not verify deleted stack resources; cleanup is unverified"
    jq -e '.StackResourceSummaries | type == "array" and length > 0 and
        all(.[]; .ResourceStatus == "DELETE_COMPLETE")' <<<"$resources" >/dev/null ||
        fail "stack contains retained, failed, or unknown resources; cleanup is incomplete"
    printf '==> Verified deletion of all resources in stack %s. External resources are preserved.\n' "$STACK_NAME"
}

parse_deployment_options() {
    local configuration_option=""
    local build_option=""
    local sam_incompatible_option=""

    reject_retired_processor_overrides
    while [ "$#" -gt 0 ]; do
        case "${1%%=*}" in
            --submission-throttling-rate-limit | --submission-throttling-burst-limit | \
                --query-throttling-rate-limit | --query-throttling-burst-limit)
                configuration_option="${1%%=*}"
                ;;
            --intake-function-name | --query-function-name | \
                --tiger-beetle-processor-name | --tiger-beetle-completion-processor-name | \
                --seat-reservation-processor-name | --seat-reservation-completion-processor-name | \
                --existing-ledger-counter-table-name | --ledger-counter-id | \
                --tigerbeetle-cluster-id | --tigerbeetle-addresses | --lambda-principal)
                configuration_option="${1%%=*}"
                sam_incompatible_option="$configuration_option"
                ;;
        esac
        case "$1" in
            --execution-function-name | --execution-function-name=*)
                fail "--execution-function-name is retired; use --tiger-beetle-processor-name"
                ;;
            --completion-processor-name | --completion-processor-name=*)
                fail "--completion-processor-name is retired; use --tiger-beetle-completion-processor-name"
                ;;
            --completion-function-name | --completion-function-name=*)
                fail "--completion-function-name is retired; use --tiger-beetle-completion-processor-name"
                ;;
            --profile)
                need_value "$1" "${2:-}"
                PROFILE="$2"
                shift 2
                ;;
            --profile=*)
                PROFILE="${1#*=}"
                [ -n "$PROFILE" ] || fail "empty value for --profile"
                shift
                ;;
            --region)
                need_value "$1" "${2:-}"
                REGION="$2"
                shift 2
                ;;
            --region=*)
                REGION="${1#*=}"
                [ -n "$REGION" ] || fail "empty value for --region"
                shift
                ;;
            --stack-name)
                need_value "$1" "${2:-}"
                STACK_NAME="$2"
                shift 2
                ;;
            --stack-name=*)
                STACK_NAME="${1#*=}"
                [ -n "$STACK_NAME" ] || fail "empty value for --stack-name"
                shift
                ;;
            --intake-function-name)
                need_value "$1" "${2:-}"
                INTAKE_FUNCTION_NAME="$2"
                shift 2
                ;;
            --intake-function-name=*)
                INTAKE_FUNCTION_NAME="${1#*=}"
                [ -n "$INTAKE_FUNCTION_NAME" ] ||
                    fail "empty value for --intake-function-name"
                shift
                ;;
            --query-function-name)
                need_value "$1" "${2:-}"
                QUERY_FUNCTION_NAME="$2"
                shift 2
                ;;
            --query-function-name=*)
                QUERY_FUNCTION_NAME="${1#*=}"
                [ -n "$QUERY_FUNCTION_NAME" ] ||
                    fail "empty value for --query-function-name"
                shift
                ;;
            --submission-throttling-rate-limit | --submission-throttling-rate-limit=* | \
                --submission-throttling-burst-limit | --submission-throttling-burst-limit=* | \
                --query-throttling-rate-limit | --query-throttling-rate-limit=* | \
                --query-throttling-burst-limit | --query-throttling-burst-limit=*)
                local throttle_option="${1%%=*}" throttle_value throttle_variable
                if [[ "$1" = *=* ]]; then
                    throttle_value="${1#*=}"
                    [ -n "$throttle_value" ] || fail "empty value for $throttle_option"
                    shift
                else
                    need_value "$1" "${2:-}"
                    throttle_value="$2"
                    shift 2
                fi
                case "$throttle_option" in
                    --submission-throttling-rate-limit) throttle_variable=SUBMISSION_THROTTLING_RATE_LIMIT ;;
                    --submission-throttling-burst-limit) throttle_variable=SUBMISSION_THROTTLING_BURST_LIMIT ;;
                    --query-throttling-rate-limit) throttle_variable=QUERY_THROTTLING_RATE_LIMIT ;;
                    --query-throttling-burst-limit) throttle_variable=QUERY_THROTTLING_BURST_LIMIT ;;
                esac
                printf -v "$throttle_variable" '%s' "$throttle_value"
                SAM_ROUTE_OVERRIDES+=" $throttle_variable "
                ;;
            --tiger-beetle-processor-name)
                need_value "$1" "${2:-}"
                TIGER_BEETLE_PROCESSOR_NAME="$2"
                shift 2
                ;;
            --tiger-beetle-processor-name=*)
                TIGER_BEETLE_PROCESSOR_NAME="${1#*=}"
                [ -n "$TIGER_BEETLE_PROCESSOR_NAME" ] ||
                    fail "empty value for --tiger-beetle-processor-name"
                shift
                ;;
            --tiger-beetle-completion-processor-name)
                need_value "$1" "${2:-}"
                TIGER_BEETLE_COMPLETION_PROCESSOR_NAME="$2"
                shift 2
                ;;
            --tiger-beetle-completion-processor-name=*)
                TIGER_BEETLE_COMPLETION_PROCESSOR_NAME="${1#*=}"
                [ -n "$TIGER_BEETLE_COMPLETION_PROCESSOR_NAME" ] ||
                    fail "empty value for --tiger-beetle-completion-processor-name"
                shift
                ;;
            --seat-reservation-processor-name | --seat-reservation-processor-name=* | \
                --seat-reservation-completion-processor-name | --seat-reservation-completion-processor-name=* | \
                --existing-ledger-counter-table-name | --existing-ledger-counter-table-name=* | \
                --ledger-counter-id | --ledger-counter-id=*)
                local seat_option="${1%%=*}" seat_value
                if [[ "$1" = *=* ]]; then
                    seat_value="${1#*=}"
                    [ -n "$seat_value" ] || fail "empty value for $seat_option"
                    shift
                else
                    need_value "$1" "${2:-}"
                    seat_value="$2"
                    shift 2
                fi
                case "$seat_option" in
                    --seat-reservation-processor-name) SEAT_RESERVATION_PROCESSOR_NAME="$seat_value" ;;
                    --seat-reservation-completion-processor-name) SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME="$seat_value" ;;
                    --existing-ledger-counter-table-name) EXISTING_LEDGER_COUNTER_TABLE_NAME="$seat_value" ;;
                    --ledger-counter-id) LEDGER_COUNTER_ID="$seat_value" ;;
                esac
                ;;
            --tigerbeetle-cluster-id)
                need_value "$1" "${2:-}"
                TIGERBEETLE_CLUSTER_ID="$2"
                shift 2
                ;;
            --tigerbeetle-cluster-id=*)
                TIGERBEETLE_CLUSTER_ID="${1#*=}"
                [ -n "$TIGERBEETLE_CLUSTER_ID" ] ||
                    fail "empty value for --tigerbeetle-cluster-id"
                shift
                ;;
            --tigerbeetle-addresses)
                need_value "$1" "${2:-}"
                TIGERBEETLE_ADDRESSES="$2"
                shift 2
                ;;
            --tigerbeetle-addresses=*)
                TIGERBEETLE_ADDRESSES="${1#*=}"
                [ -n "$TIGERBEETLE_ADDRESSES" ] ||
                    fail "empty value for --tigerbeetle-addresses"
                shift
                ;;
            --lambda-principal)
                need_value "$1" "${2:-}"
                LAMBDA_PRINCIPAL="$2"
                shift 2
                ;;
            --lambda-principal=*)
                LAMBDA_PRINCIPAL="${1#*=}"
                [ -n "$LAMBDA_PRINCIPAL" ] || fail "empty value for --lambda-principal"
                shift
                ;;
            --use-local-libs)
                build_option=--use-local-libs
                USE_LOCAL_LIBS=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --dev)
                DEV=1
                shift
                ;;
            --sam)
                SAM_ONLY=1
                shift
                ;;
            --cleanup)
                CLEANUP=1
                shift
                ;;
            --no-url-check)
                build_option=--no-url-check
                CHECK_URL=0
                shift
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            --enable-wireguard-gateway | --vpc-id | --vpc-id=* | \
                --gateway-public-subnet-id | --gateway-public-subnet-id=* | \
                --lambda-subnet-id | --lambda-subnet-id=* | \
                --lambda-route-table-id | --lambda-route-table-id=* | \
                --lambda-subnet-cidr | --lambda-subnet-cidr=* | \
                --wireguard-private-key-parameter-name | \
                --wireguard-private-key-parameter-name=* | \
                --wireguard-private-key-parameter-version | \
                --wireguard-private-key-parameter-version=* | \
                --wireguard-gateway-public-key | \
                --wireguard-gateway-public-key=* | \
                --wireguard-workstation-public-key | \
                --wireguard-workstation-public-key=* | \
                --wireguard-instance-type | --wireguard-instance-type=*)
                fail "$1 is no longer accepted by deploy.sh; use wireguard-gateway-setup.sh"
                ;;
            *) fail "unknown option: $1" ;;
        esac
    done
    if [ "$SAM_ONLY" -eq 1 ]; then
        [ "$DEV" -eq 0 ] && [ "$CLEANUP" -eq 0 ] && [ "$USE_LOCAL_LIBS" -eq 0 ] ||
            fail "--sam cannot be combined with --dev, --cleanup, or --use-local-libs"
        [ -z "$sam_incompatible_option" ] ||
            fail "$sam_incompatible_option requires a full deployment; --sam preserves existing stack parameters"
        [ "$DEPLOYMENT_CONTROLLER" = preserve_wireguard_state ] ||
            fail "WireGuard lifecycle or custom controllers require a full deployment; --sam updates the existing template"
    fi
    if [ "$CLEANUP" -eq 1 ]; then
        [ "$DEV" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] ||
            fail "--cleanup is teardown-only and cannot be combined with --dev or --dry-run"
        [ -z "$configuration_option$build_option" ] ||
            fail "--cleanup accepts only profile, region, and stack selection; remove deployment/build options"
        [ "$DEPLOYMENT_CONTROLLER" = preserve_wireguard_state ] ||
            fail "--cleanup uses deploy.sh's guarded teardown controller; custom or WireGuard deployment controllers are incompatible"
    fi
    if [ "$DEV" -eq 1 ]; then
        [ -z "$configuration_option" ] ||
            fail "$configuration_option requires a full deployment; --dev syncs code only"
        [ "$DEPLOYMENT_CONTROLLER" = preserve_wireguard_state ] ||
            fail "WireGuard lifecycle or custom controllers require a full deployment; --dev syncs code only"
    fi
}

validate_lambda_bootstraps() {
    local bootstrap artifact_type tiger_beetle_processor_artifact_type

    for bootstrap in \
        zig-out/bin/intake/bootstrap \
        zig-out/bin/query/bootstrap \
        zig-out/bin/authentication/bootstrap \
        zig-out/bin/tiger_beetle_completion_processor/bootstrap \
        zig-out/bin/seat_reservation_processor/bootstrap \
        zig-out/bin/seat_reservation_completion_processor/bootstrap
    do
        artifact_type="$(file "$bootstrap")"
        case "$artifact_type" in
            *"ELF 64-bit LSB executable"*aarch64*"statically linked"*"stripped"*) ;;
            *) fail "unexpected bootstrap artifact type: $artifact_type" ;;
        esac
        printf '%s\n' "$artifact_type"
    done

    tiger_beetle_processor_artifact_type="$(file zig-out/bin/tiger_beetle_processor/bootstrap)"
    case "$tiger_beetle_processor_artifact_type" in
        *"ELF 64-bit LSB executable"*aarch64*"dynamically linked"*"stripped"*) ;;
        *) fail "unexpected TigerBeetle processor bootstrap artifact type: $tiger_beetle_processor_artifact_type" ;;
    esac
    printf '%s\n' "$tiger_beetle_processor_artifact_type"
}

validate_lambda_archives() {
    local archive archive_contents

    for archive in \
        zig-out/packages/intake-lambda.zip \
        zig-out/packages/query-lambda.zip \
        zig-out/packages/authentication-lambda.zip \
        zig-out/packages/tiger-beetle-processor.zip \
        zig-out/packages/tiger-beetle-completion-processor.zip \
        zig-out/packages/seat-reservation-processor.zip \
        zig-out/packages/seat-reservation-completion-processor.zip
    do
        [ -s "$archive" ] || fail "$archive was not created or is empty"
        archive_contents="$(unzip -Z1 "$archive")" || fail "could not read $archive"
        [ "$archive_contents" = bootstrap ] ||
            fail "$archive must contain only a root-level bootstrap"
    done
}

resolve_operations_api_url() {
    OPERATIONS_API_URL="$(aws cloudformation describe-stacks \
        --stack-name "$STACK_NAME" \
        --query "Stacks[0].Outputs[?OutputKey=='OperationsApiUrl'].OutputValue | [0]" \
        --output text --region "$REGION")"
    printf '%s' "$OPERATIONS_API_URL" | jq -Rse \
        'test("^https://(\\[[0-9a-fA-F:.]+\\]|[^/?#@:[:space:]]+)(:[0-9]+)?/?$")' \
        >/dev/null || fail "stack output OperationsApiUrl is missing or invalid"
}

probe_operations_api() {
    local expected="$1" method="$2" path="$3" token="${4:-}" body="${5:-}"
    local status
    local arguments=(-L -sS -o /dev/null -w '%{http_code}' -X "$method")
    if [ -n "$token" ]; then arguments+=(-H "Authorization: Bearer $token"); fi
    if [ -n "$body" ]; then arguments+=(--data-binary "$body"); fi
    status="$(curl "${arguments[@]}" "${OPERATIONS_API_URL%/}$path")"
    [ "$status" = "$expected" ] ||
        fail "$method $path returned HTTP $status; expected $expected"
    printf '%s %s: HTTP %s (expected %s)\n' "$method" "$path" "$status" "$expected"
}

check_operations_api() {
    local id=00000000-0000-4000-8000-000000000000 token
    printf '==> Checking matching-route authentication\n'
    probe_operations_api 401 POST /operations
    probe_operations_api 401 GET "/operations/$id"
    token="$(./zig-out/bin/paseto issue \
        --subject "deploy-query-test-${RANDOM}-${RANDOM}" --ttl-seconds 60)"
    printf '==> Checking authenticated missing Operation and invalid submissions\n'
    probe_operations_api 404 GET "/operations/$id" "$token"
    probe_operations_api 400 POST /operations "$token"
    probe_operations_api 400 POST /operations "$token" '{}'
    printf '==> Checking native gateway unmatched routes and methods\n'
    probe_operations_api 404 GET /operations "$token"
    probe_operations_api 404 POST "/operations/$id" "$token"
    probe_operations_api 404 GET / "$token"
    probe_operations_api 404 GET /unsupported "$token"
}

run_deployment() {
    local resolve_missing_arns=0

    parse_deployment_options "$@"
    if [ "$SAM_ONLY" -eq 1 ]; then
        cd "$(dirname "${BASH_SOURCE[0]}")"
        run_sam_update
        return
    fi
    if [ "$CLEANUP" -eq 1 ]; then
        cd "$(dirname "${BASH_SOURCE[0]}")"
        trap deployment_cleanup EXIT
        run_owned_resource_cleanup
        return
    fi
    if [ "$DEV" -eq 0 ]; then
        validate_route_throttles
        if [ -z "$GITHUB_CLIENT_SECRET_ARN" ] || [ -z "$PASETO_SIGNING_KEY_SECRET_ARN" ]; then
            resolve_missing_arns=1
        else
            validate_github_exchange_configuration
        fi
        validate_tiger_beetle_completion_processor_name
        validate_seat_configuration
    fi

    cd "$(dirname "${BASH_SOURCE[0]}")"
    CACHE_DIR=".zig-cache-deploy"
    GLOBAL_CACHE_DIR=".zig-global-cache-deploy"
    if [ "$DEV" -eq 1 ]; then
        CACHE_DIR=".zig-cache-dev"
        GLOBAL_CACHE_DIR=".zig-global-cache-dev"
    fi
    trap deployment_cleanup EXIT

    if [ "$DEV" -eq 0 ]; then
        validate_tigerbeetle_configuration
    fi

    if [ "$DRY_RUN" -eq 0 ] || [ "$resolve_missing_arns" -eq 1 ]; then
        need_command aws
        prepare_aws_sso_session "$PROFILE"
        if [ "$DRY_RUN" -eq 0 ]; then
            ensure_stack_not_in_progress
        fi
        if [ "$resolve_missing_arns" -eq 1 ]; then
            load_stack_authentication_arns
            validate_github_exchange_configuration
        fi
    fi
    if [ "$DRY_RUN" -eq 0 ]; then
        if [ "$DEV" -eq 1 ]; then
            load_development_function_ids
        fi
        if [ "$DEV" -eq 0 ]; then
            validate_existing_intake_name "$INTAKE_FUNCTION_NAME"
        fi
    fi

    if [ "$DEV" -eq 0 ]; then
        [ -n "$PASETO_PUBLIC_KEY" ] ||
            fail "PASETO_PUBLIC_KEY is required; generate one with: zig-out/bin/paseto keygen"
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ "$CHECK_URL" -eq 1 ]; then
        [ -n "${PASETO_PRIVATE_KEY:-}" ] ||
            fail "PASETO_PRIVATE_KEY is required for the authenticated Operations API checks"
    fi
    if [ "$DEV" -eq 0 ]; then
        invoke_deployment_controller plan
    fi

    need_command zig
    need_command unzip
    need_command file
    need_command sam
    if [ "$DRY_RUN" -eq 0 ] && [ "$CHECK_URL" -eq 1 ]; then
        need_command curl
    fi
    [[ "$(zig version)" == 0.17.* ]] || fail "Lambda builds require Zig 0.17.x"

    LOCAL_FORKS=()
    if [ "$USE_LOCAL_LIBS" -eq 1 ]; then
        [ -d "$LOCAL_AWS_LAMBDA_ROOT" ] ||
            fail "local aws_lambda checkout not found: $LOCAL_AWS_LAMBDA_ROOT"
        [ -f "$LOCAL_AWS_LAMBDA_ROOT/build.zig.zon" ] ||
            fail "local aws_lambda checkout missing build.zig.zon: $LOCAL_AWS_LAMBDA_ROOT"
        [ -f "$LOCAL_AWS_LAMBDA_ROOT/src/root.zig" ] ||
            fail "local aws_lambda checkout missing src/root.zig: $LOCAL_AWS_LAMBDA_ROOT"
        LOCAL_FORKS+=("$LOCAL_AWS_LAMBDA_ROOT")
    fi

    ZIG_BUILD_ARGS=(--cache-dir "$CACHE_DIR")
    if [ "${#LOCAL_FORKS[@]}" -gt 0 ]; then
        printf '==> Using local Zig package forks\n'
        for path in "${LOCAL_FORKS[@]}"; do
            printf '    %s\n' "$path"
            ZIG_BUILD_ARGS+=(--fork="$path")
        done
    fi

    printf '==> Removing obsolete root Lambda bootstrap\n'
    rm -f zig-out/bin/bootstrap

    printf '==> Building and packaging Linux ARM64 Lambda bootstraps\n'
    ZIG_GLOBAL_CACHE_DIR="$GLOBAL_CACHE_DIR" zig build package "${ZIG_BUILD_ARGS[@]}" --release -Darch=arm

    validate_lambda_bootstraps
    [ ! -e zig-out/bin/bootstrap ] || fail "obsolete zig-out/bin/bootstrap was recreated"

    printf '==> Validating Lambda zip archives\n'
    validate_lambda_archives

    if [ "$DEV" -eq 0 ]; then
        printf '==> Validating SAM template\n'
        sam validate --template-file template.yaml --region "$REGION"
        sam validate --lint --template-file template.yaml --region "$REGION"
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        if [ "$DEV" -eq 1 ]; then
            printf '==> Development dry run complete. Skipped SAM sync.\n'
        else
            printf '==> Dry run complete. Skipped SAM deploy.\n'
        fi
        return 0
    fi

    if [ "$DEV" -eq 1 ]; then
        printf '==> Syncing Lambda code to existing development stack %s in %s\n' \
            "$STACK_NAME" "$REGION"
        sam sync \
            --template-file template.yaml \
            --stack-name "$STACK_NAME" \
            --region "$REGION" \
            --profile "$PROFILE" \
            --code \
            --no-watch \
            --no-dependency-layer \
            "${DEVELOPMENT_RESOURCE_ARGS[@]}" <<< 'Y' ||
            fail "development code sync failed; some functions may already have updated"
    else
        deploy_stack_and_resolve_controller_outputs
    fi

    OPERATIONS_TABLE_NAME="$(aws cloudformation describe-stack-resource \
        --stack-name "$STACK_NAME" \
        --logical-resource-id OperationsTable \
        --query StackResourceDetail.PhysicalResourceId \
        --output text \
        --region "$REGION")"
    case "$OPERATIONS_TABLE_NAME" in
        "" | None) fail "stack resource OperationsTable has no physical name" ;;
    esac

    printf '==> Waiting for DynamoDB table %s\n' "$OPERATIONS_TABLE_NAME"
    aws dynamodb wait table-exists \
        --table-name "$OPERATIONS_TABLE_NAME" \
        --region "$REGION"

    printf '==> DynamoDB table summary\n'
    aws dynamodb describe-table \
        --table-name "$OPERATIONS_TABLE_NAME" \
        --query '{TableName:Table.TableName,TableStatus:Table.TableStatus,BillingMode:Table.BillingModeSummary.BillingMode,AttributeDefinitions:Table.AttributeDefinitions,KeySchema:Table.KeySchema,LocalSecondaryIndexesPresent:length(not_null(Table.LocalSecondaryIndexes, `[]`)) > `0`,GlobalSecondaryIndexesPresent:length(not_null(Table.GlobalSecondaryIndexes, `[]`)) > `0`}' \
        --output json \
        --region "$REGION"

    TABLE_VALIDATION="$(aws dynamodb describe-table \
        --table-name "$OPERATIONS_TABLE_NAME" \
        --query 'Table.[TableName,TableStatus,BillingModeSummary.BillingMode,length(AttributeDefinitions),AttributeDefinitions[0].AttributeName,AttributeDefinitions[0].AttributeType,length(KeySchema),KeySchema[0].AttributeName,KeySchema[0].KeyType,length(not_null(LocalSecondaryIndexes, `[]`)),length(not_null(GlobalSecondaryIndexes, `[]`))]' \
        --output text \
        --region "$REGION")"
    read -r \
        ACTUAL_TABLE_NAME \
        TABLE_STATUS \
        BILLING_MODE \
        ATTRIBUTE_COUNT \
        ATTRIBUTE_NAME \
        ATTRIBUTE_TYPE \
        KEY_COUNT \
        KEY_NAME \
        KEY_TYPE \
        LOCAL_INDEX_COUNT \
        GLOBAL_INDEX_COUNT <<<"$TABLE_VALIDATION"

    [ "$ACTUAL_TABLE_NAME" = "$OPERATIONS_TABLE_NAME" ] ||
        fail "DynamoDB table name $ACTUAL_TABLE_NAME does not match stack resource $OPERATIONS_TABLE_NAME"
    [ "$TABLE_STATUS" = ACTIVE ] ||
        fail "DynamoDB table status is $TABLE_STATUS; expected ACTIVE"
    [ "$BILLING_MODE" = PAY_PER_REQUEST ] ||
        fail "DynamoDB billing mode is $BILLING_MODE; expected PAY_PER_REQUEST"
    [ "$ATTRIBUTE_COUNT" = 1 ] ||
        fail "DynamoDB table has $ATTRIBUTE_COUNT attribute definitions; expected 1"
    [ "$ATTRIBUTE_NAME" = id ] ||
        fail "DynamoDB attribute name is $ATTRIBUTE_NAME; expected id"
    [ "$ATTRIBUTE_TYPE" = S ] ||
        fail "DynamoDB id attribute type is $ATTRIBUTE_TYPE; expected S"
    [ "$KEY_COUNT" = 1 ] ||
        fail "DynamoDB table has $KEY_COUNT key schema entries; expected 1"
    [ "$KEY_NAME" = id ] ||
        fail "DynamoDB key name is $KEY_NAME; expected id"
    [ "$KEY_TYPE" = HASH ] ||
        fail "DynamoDB id key type is $KEY_TYPE; expected HASH"
    [ "$LOCAL_INDEX_COUNT" = 0 ] ||
        fail "DynamoDB table has $LOCAL_INDEX_COUNT local secondary indexes; expected 0"
    [ "$GLOBAL_INDEX_COUNT" = 0 ] ||
        fail "DynamoDB table has $GLOBAL_INDEX_COUNT global secondary indexes; expected 0"

    TIGERBEETLE_QUEUE_URL="$(aws cloudformation describe-stack-resource \
        --stack-name "$STACK_NAME" \
        --logical-resource-id TigerBeetleQueue \
        --query StackResourceDetail.PhysicalResourceId \
        --output text \
        --region "$REGION")"
    case "$TIGERBEETLE_QUEUE_URL" in
        "" | None) fail "stack resource TigerBeetleQueue has no physical URL" ;;
    esac

    printf '==> TigerBeetle SQS queue summary\n'
    aws sqs get-queue-attributes \
        --queue-url "$TIGERBEETLE_QUEUE_URL" \
        --attribute-names \
        QueueArn \
        SqsManagedSseEnabled \
        VisibilityTimeout \
        MessageRetentionPeriod \
        ReceiveMessageWaitTimeSeconds \
        --query Attributes \
        --output json \
        --region "$REGION"

    resolve_operations_api_url
    printf 'OperationsApiUrl: %s\n' "$OPERATIONS_API_URL"
    if [ "$CHECK_URL" -eq 1 ]; then
        check_operations_api
    fi

    trap - ERR
    DEPLOYMENT_STARTED=0
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return 0
fi

run_deployment "$@"
