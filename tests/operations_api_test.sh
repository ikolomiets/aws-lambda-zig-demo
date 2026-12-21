#!/usr/bin/env bash
set -euo pipefail
REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail_test() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
contains() { case "$1" in *"$2"*) ;; *) fail_test "missing: $2" ;; esac; }
absent() { case "$1" in *"$2"*) fail_test "unexpected: $2" ;; esac; }
contains_line() { grep -Fxq "$2" <<<"$1" || fail_test "missing line: $2"; }

route_definition() {
    awk -v route="          $2:" '
        $0 == route { found = 1; next }
        found && $0 !~ /^           / && $0 !~ /^ *$/ { exit }
        found { print }
    ' <<<"$1"
}

assert_route_integrations() {
    local definition route method function
    for definition in '/operations post IntakeFunction' '/operations/{id} get QueryFunction'; do
        read -r route method function <<<"$definition"
        definition="$(route_definition "$1" "$route")"
        contains_line "$definition" "            $method:"
        [ "$(grep -Ec '^            [a-z-]+:' <<<"$definition")" -eq 1 ] ||
            fail_test "expected one method for $route"
        contains_line "$definition" '              x-amazon-apigateway-integration:'
        contains_line "$definition" '                type: aws_proxy'
        contains_line "$definition" '                payloadFormatVersion: "2.0"'
        contains_line "$definition" "                uri: !Sub arn:\${AWS::Partition}:apigateway:\${AWS::Region}:lambda:path/2015-03-31/functions/\${$function.Arn}/invocations"
        [ "$(grep -c 'payloadFormatVersion:' <<<"$definition")" -eq 1 ] ||
            fail_test "expected one payload format for $route"
        [ "$(grep -c '^[[:space:]]*uri:' <<<"$definition")" -eq 1 ] ||
            fail_test "expected one integration URI for $route"
    done
}

api="$(sed -n '/^  OperationsApi:/,/^  [A-Za-z]/p' "$REPOSITORY_ROOT/template.yaml" | sed '$d')"
contains "$api" 'Type: AWS::Serverless::HttpApi'
contains "$api" 'StageName: $default'
contains "$api" 'DisableExecuteApiEndpoint: false'
assert_route_integrations "$api"
# Negative fixtures must fail the same assertions used for the real template.
swapped="${api//IntakeFunction.Arn/TemporaryFunction.Arn}"
swapped="${swapped//QueryFunction.Arn/IntakeFunction.Arn}"
swapped="${swapped//TemporaryFunction.Arn/QueryFunction.Arn}"
if (assert_route_integrations "$swapped") >/dev/null 2>&1; then
    fail_test 'swapped Lambda integrations passed route checks'
fi
wrong_version="${api/payloadFormatVersion: \"2.0\"/payloadFormatVersion: \"1.0\"}"
if (assert_route_integrations "$wrong_version") >/dev/null 2>&1; then
    fail_test 'incorrect route payload version passed route checks'
fi
wrong_method="${api/            post:/            put:}"
if (assert_route_integrations "$wrong_method") >/dev/null 2>&1; then
    fail_test 'incorrect route method passed route checks'
fi
[ "$(printf '%s\n' "$api" | grep -c 'payloadFormatVersion: "2.0"')" -eq 9 ] || fail_test 'expected nine payload 2.0 integrations'
[ "$(printf '%s\n' "$api" | grep -c '^          /')" -eq 14 ] || fail_test 'expected fourteen paths'
[ "$(printf '%s\n' "$api" | grep -c 'type: aws_proxy')" -eq 9 ] || fail_test 'expected nine proxy integrations'
[ "$(printf '%s\n' "$api" | grep -Ec '^            (get|head|post|put|patch|delete|options|trace):')" -eq 19 ] ||
    fail_test 'expected exactly nineteen route methods'
for schema_path in /.well-known/api-catalog /openapi.yaml '/schemas/{version}/openapi.yaml' \
    /docs/seat-reservations.md /llms.txt; do
    schema_route="$(route_definition "$api" "$schema_path")"
    for method in get head; do
        schema_method="$(awk -v method="            $method:" '
            $0 == method { found = 1; next }
            found && /^            [a-z]/ { exit }
            found { print }
        ' <<<"$schema_route")"
        contains_line "$schema_method" '                type: http_proxy'
        contains_line "$schema_method" "                httpMethod: $(tr '[:lower:]' '[:upper:]' <<<"$method")"
        contains_line "$schema_method" '                payloadFormatVersion: "1.0"'
        contains_line "$schema_method" "                  - https://\${SchemaDomain}$schema_path"
        contains_line "$schema_method" '                  - SchemaDomain: !ImportValue openapi-schemas-DistributionDomainName'
    done
done
absent "$api" '$default:'
absent "$api" 'x-amazon-apigateway-any-method'
absent "$api" 'Auth:'
absent "$api" 'security:'
absent "$api" 'DefaultRouteSettings:'

schema_policy="$(sed -n '/^  SchemaBucketPolicy:/,/^Outputs:/p' "$REPOSITORY_ROOT/template-openapi-schemas.yaml")"
contains_line "$schema_policy" "              - !Sub '\${SchemaBucket.Arn}/.well-known/api-catalog'"
contains_line "$schema_policy" "              - !Sub '\${SchemaBucket.Arn}/docs/seat-reservations.md'"
contains_line "$schema_policy" "              - !Sub '\${SchemaBucket.Arn}/llms.txt'"
[ "$(grep -Fc '.well-known' <<<"$schema_policy")" -eq 1 ] || fail_test 'unexpected catalog policy resource'

template="$REPOSITORY_ROOT/template.yaml"
template_section() {
    awk -v key="  $1:" -v section="${2:-}" '
        found && /^([A-Za-z]|  [A-Za-z])/ { exit }
        /^[A-Za-z]/ { in_section = (section == "" || $0 == (section ":")) }
        in_section && $0 == key { found = 1 }
        found { print }
    ' "$template"
}
absent "$(cat "$template")" 'EnableGitHubExchange'
absent "$(cat "$template")" 'GitHubExchangeEnabled'
required="$(template_section GitHubExchangeInputsRequired)"
absent "$required" 'RuleCondition:'
contains_line "$required" '      - Assert: !Not [!Equals [!Ref GitHubClientSecretArn, !Ref PasetoSigningKeySecretArn]]'
for parameter in GitHubClientId GitHubClientSecretArn PasetoSigningKeySecretArn; do
    declaration="$(template_section "$parameter")"
    contains_line "$declaration" '    Type: String'
    absent "$declaration" 'Default:'
    contains "$declaration" 'AllowedPattern:'
    pattern="$(sed -n "s/^    AllowedPattern: '\(.*\)'$/\1/p" <<<"$declaration")"
    if [[ "" =~ $pattern ]]; then fail_test "template permits an empty $parameter"; fi
done
auth_routes=(
    'post /auth/github/exchange AuthenticationApiPermission'
    'post /auth/paseto/exchange AuthenticationPasetoExchangeApiPermission'
    'post /auth/github/device/start AuthenticationDeviceStartApiPermission'
    'post /auth/github/device/poll AuthenticationDevicePollApiPermission'
    'get /auth/github/authorize AuthenticationAuthorizeApiPermission'
    'get /auth/github/callback AuthenticationCallbackApiPermission'
    'post /auth/github/redeem AuthenticationRedeemApiPermission'
)
expected_auth_route="$(cat <<'YAML'
            post:
              responses: {}
              x-amazon-apigateway-integration:
                type: aws_proxy
                httpMethod: POST
                payloadFormatVersion: "2.0"
                uri: !Sub arn:${AWS::Partition}:apigateway:${AWS::Region}:lambda:path/2015-03-31/functions/${AuthenticationFunction.Arn}/invocations
YAML
)"
source_arn='arn:${AWS::Partition}:execute-api:${AWS::Region}:${AWS::AccountId}:${OperationsApi}/$default'
for auth_route in "${auth_routes[@]}"; do
    read -r method path permission <<<"$auth_route"
    contains_line "$api" "          $path:"
    [ "$(route_definition "$api" "$path" | sed '/^$/d')" = "${expected_auth_route/post:/$method:}" ] ||
        fail_test "$path must expose only $method unconditionally"
    grant="$(template_section "$permission")"
    contains_line "$grant" '    Type: AWS::Lambda::Permission'
    absent "$grant" 'Condition:'
    contains_line "$grant" '      FunctionName: !Ref AuthenticationFunction'
    contains_line "$grant" '      Action: lambda:InvokeFunction'
    contains_line "$grant" '      Principal: apigateway.amazonaws.com'
    contains_line "$grant" '      SourceAccount: !Ref AWS::AccountId'
    case "$method" in get) method=GET ;; post) method=POST ;; esac
    contains_line "$grant" "      SourceArn: !Sub $source_arn/$method$path"
done
[ "$(grep -Fxc '      FunctionName: !Ref AuthenticationFunction' "$template")" -eq 7 ] ||
    fail_test 'expected exactly seven invocation grants for authentication'

contains_line "$(cat "$template")" '  OperationsBrowserCorsEnabled: !Not [!Equals [!Ref OperationsBrowserOrigins, ""]]'
contains_line "$(template_section OperationsBrowserOrigins)" '    Default: ""'
expected_cors="$(cat <<'YAML'
        x-amazon-apigateway-cors: !If
          - OperationsBrowserCorsEnabled
          - allowOrigins: !Split [",", !Ref OperationsBrowserOrigins]
            allowMethods: [GET, POST, OPTIONS]
            allowHeaders: [Authorization, Content-Type]
            exposeHeaders: [Retry-After]
          - !Ref AWS::NoValue
YAML
)"
cors="$(sed -n '/^        x-amazon-apigateway-cors:/,/^        paths:/p' <<<"$api" | sed '$d')"
[ "$cors" = "$expected_cors" ] || fail_test 'gateway CORS policy differs'

contains_line "$(template_section PendingSignInTable)" '    Type: AWS::DynamoDB::Table'
absent "$(template_section PendingSignInTable)" 'Condition:'
contains_line "$(template_section PendingSignInTable)" '    DeletionPolicy: Delete'
expected_table="$(cat <<'YAML'
      BillingMode: PAY_PER_REQUEST
      AttributeDefinitions:
        - AttributeName: id
          AttributeType: S
      KeySchema:
        - AttributeName: id
          KeyType: HASH
      TimeToLiveSpecification:
        AttributeName: expires_at
        Enabled: true
YAML
)"
[ "$(template_section PendingSignInTable | sed -n '/^    Properties:/,$p' | sed '1d;/^$/d')" = "$expected_table" ] ||
    fail_test 'Pending Sign-in table key or TTL differs from the adapter'

auth_function="$(template_section AuthenticationFunction)"
contains_line "$auth_function" '    Type: AWS::Serverless::Function'
absent "$auth_function" 'Condition:'
contains_line "$auth_function" '      FunctionName: !Ref AuthenticationFunctionName'
contains_line "$auth_function" '      CodeUri: zig-out/packages/authentication-lambda.zip'
contains_line "$auth_function" '      Handler: bootstrap'
expected_auth_permissions="$(cat <<'YAML'
        - AWSLambdaBasicExecutionRole
        - Version: "2012-10-17"
          Statement:
            - Effect: Allow
              Action: secretsmanager:GetSecretValue
              Resource:
                - !Ref GitHubClientSecretArn
                - !Ref PasetoSigningKeySecretArn
            - Effect: Allow
              Action:
                - dynamodb:GetItem
                - dynamodb:PutItem
                - dynamodb:UpdateItem
              Resource: !GetAtt PendingSignInTable.Arn
YAML
)"
auth_permissions="$(sed -n '/^      Policies:/,/^      Environment:/p' <<<"$auth_function" | sed '1d;$d')"
[ "$auth_permissions" = "$expected_auth_permissions" ] || fail_test 'authentication role scope differs'
[ "$(grep -c 'secretsmanager:' "$template")" -eq 3 ] ||
    fail_test 'expected only the two ARN parameter patterns and the authentication role action'
expected_auth_environment="$(cat <<'YAML'
          METRICS_STACK_NAME: !Ref AWS::StackName
          GITHUB_CLIENT_ID: !Ref GitHubClientId
          GITHUB_CLIENT_SECRET_ARN: !Ref GitHubClientSecretArn
          GITHUB_OAUTH_CALLBACK_URL: !Ref GitHubOAuthCallbackUrl
          GITHUB_BROWSER_REDIRECT_URIS: !Ref GitHubBrowserRedirectUris
          PASETO_SIGNING_KEY_SECRET_ARN: !Ref PasetoSigningKeySecretArn
          PASETO_PUBLIC_KEY: !Ref PasetoPublicKey
          PENDING_SIGN_IN_TABLE_NAME: !Ref PendingSignInTable
YAML
)"
[ "$(sed -n '/^        Variables:/,$p' <<<"$auth_function" | sed '1d;/^$/d')" = "$expected_auth_environment" ] ||
    fail_test 'authentication environment must contain only the configured values and secret references'
auth_name_parameter="$(template_section AuthenticationFunctionName Parameters)"
contains_line "$auth_name_parameter" '    Type: String'
contains_line "$auth_name_parameter" '    Default: authentication-lambda'
auth_name_output="$(template_section AuthenticationFunctionName Outputs)"
absent "$auth_name_output" 'Condition:'
contains_line "$auth_name_output" '    Value: !Ref AuthenticationFunction'
for setting in \
    'SubmissionThrottlingRateLimit 200' 'SubmissionThrottlingBurstLimit 40' \
    'QueryThrottlingRateLimit 600' 'QueryThrottlingBurstLimit 120'
do
    read -r parameter default <<<"$setting"
    declaration="$(sed -n "/^  $parameter:/,/^  [A-Za-z]/p" "$REPOSITORY_ROOT/template.yaml" | sed '$d')"
    contains "$declaration" 'Type: Number'
    contains_line "$declaration" "    Default: $default"
    contains "$declaration" 'MinValue: 0'
done
settings="$(sed -n '/^      RouteSettings:/,/^      [A-Za-z]/p' <<<"$api" | sed '$d')"
[ "$(printf '%s\n' "$settings" | grep -c '^        "')" -eq 2 ] || fail_test 'expected two route throttle settings'
submission="$(sed -n '/^        "POST \/operations":/,/^        "GET /p' <<<"$settings" | sed '$d')"
query="$(sed -n '/^        "GET \/operations\/{id}":/,$p' <<<"$settings")"
contains "$submission" 'ThrottlingRateLimit: !Ref SubmissionThrottlingRateLimit'
contains "$submission" 'ThrottlingBurstLimit: !Ref SubmissionThrottlingBurstLimit'
contains "$query" 'ThrottlingRateLimit: !Ref QueryThrottlingRateLimit'
contains "$query" 'ThrottlingBurstLimit: !Ref QueryThrottlingBurstLimit'
contains_line "$(template_section IntakeFunction Resources)" '      ReservedConcurrentExecutions: 50'
contains_line "$(template_section QueryFunction Resources)" '      ReservedConcurrentExecutions: 150'
for pair in 'IntakeApiPermission IntakeFunction POST/operations' \
    'QueryApiPermission QueryFunction GET/operations/*'
do
    read -r permission function route <<<"$pair"
    grant="$(sed -n "/^  $permission:/,/^  [A-Za-z]/p" "$REPOSITORY_ROOT/template.yaml" | sed '$d')"
    contains "$grant" 'Action: lambda:InvokeFunction'
    contains "$grant" 'Principal: apigateway.amazonaws.com'
    contains "$grant" "FunctionName: !Ref $function"
    contains_line "$grant" "      SourceArn: !Sub $source_arn/$route"
done
dashboard_name='${AWS::StackName}-operations-${AWS::Region}'
contains_line "$(template_section OperationsDashboard)" "      DashboardName: !Sub '$dashboard_name'"
output="$(sed -n '/^Outputs:/,$p' "$REPOSITORY_ROOT/template.yaml")"
contains "$output" 'OperationsApiUrl:'
contains "$output" 'https://${OperationsApi}.execute-api.${AWS::Region}.${AWS::URLSuffix}'
absent "$(cat "$REPOSITORY_ROOT/template.yaml")" 'FunctionUrl'
absent "$(cat "$REPOSITORY_ROOT/template.yaml")" 'AWS::Lambda::Url'

# Check the access-log lifecycle and delivery grant without contacting AWS.
log_group="$(sed -n '/^  OperationsApiAccessLogGroup:/,/^  [A-Za-z]/p' "$REPOSITORY_ROOT/template.yaml" | sed '$d')"
contains "$log_group" 'Type: AWS::Logs::LogGroup'
contains "$log_group" 'RetentionInDays: 7'
contains "$log_group" 'DeletionPolicy: Delete'
contains "$log_group" 'UpdateReplacePolicy: Delete'
contains "$api" 'DestinationArn: !GetAtt OperationsApiAccessLogGroup.Arn'
contains "$api" 'DependsOn: OperationsApiAccessLogPolicy'
log_policy="$(sed -n '/^  OperationsApiAccessLogPolicy:/,/^  [A-Za-z]/p' "$REPOSITORY_ROOT/template.yaml" | sed '$d')"
contains "$log_policy" 'Type: AWS::Logs::ResourcePolicy'
contains "$log_policy" 'PolicyName: !Sub'
contains "$log_policy" 'DeletionPolicy: Delete'
policy_document="$(sed -n '/^      PolicyDocument: !Sub |/,/^      [A-Za-z]/p' <<<"$log_policy" | sed '1d; /^      [A-Za-z]/d')"
jq -se 'length == 1 and (.[0] |
    .Version == "2012-10-17" and (.Statement | length) == 1 and
    (.Statement[0] |
        .Effect == "Allow" and
        .Principal == {"Service": "delivery.logs.amazonaws.com"} and
        (.Action | sort) == ["logs:CreateLogStream", "logs:PutLogEvents"] and
        .Resource == "${OperationsApiAccessLogGroup.Arn}" and
        .Condition == {
            "StringEquals": {"aws:SourceAccount": "${AWS::AccountId}"},
            "ArnLike": {"aws:SourceArn": "arn:${AWS::Partition}:logs:${AWS::Region}:${AWS::AccountId}:*"}
        }))
' <<<"$policy_document" >/dev/null || fail_test 'access-log delivery grant is missing or too broad'

log_format="$(sed -n "s/^        Format: '\(.*\)'$/\1/p" <<<"$api")"
# An exact field allowlist excludes raw paths, credentials, bodies, query strings,
# IP addresses, and extra identity/business data. All substitutions are strings.
jq -se 'length == 1 and .[0] == {
    "request_id": "$context.requestId",
    "integration_request_id": "$context.integration.requestId",
    "route_key": "$context.routeKey",
    "status": "$context.status",
    "response_latency_ms": "$context.responseLatency",
    "integration_latency_ms": "$context.integration.latency"
}' <<<"$log_format" >/dev/null || fail_test 'unexpected access-log fields or unsafe substitutions'
# Substitute into the raw format before parsing, as the gateway does. Missing
# values below are representative inputs, not promises about AWS placeholders.
for scenario in success unauthorized throttled unmatched; do
    for missing in '-' '' 'unavailable' 'null'; do
        jq -en --arg format "$log_format" --arg scenario "$scenario" --arg missing "$missing" '
            (if $scenario == "success" then
                {request_id: "gateway-success", integration_request_id: "lambda-success",
                 route_key: "GET /operations/{id}", status: "200",
                 response_latency_ms: "12", integration_latency_ms: "10"}
             elif $scenario == "unauthorized" then
                {request_id: "gateway-unauthorized", integration_request_id: "lambda-unauthorized",
                 route_key: "POST /operations", status: "401",
                 response_latency_ms: "8", integration_latency_ms: "5"}
             else
                {request_id: "gateway-rejected", integration_request_id: $missing,
                 route_key: (if $scenario == "throttled" then "POST /operations" else $missing end),
                 status: (if $scenario == "throttled" then "429" else "404" end),
                 response_latency_ms: "2", integration_latency_ms: $missing}
             end) as $expected |
            {
                "$context.requestId": $expected.request_id,
                "$context.integration.requestId": $expected.integration_request_id,
                "$context.routeKey": $expected.route_key,
                "$context.status": $expected.status,
                "$context.responseLatency": $expected.response_latency_ms,
                "$context.integration.latency": $expected.integration_latency_ms
            } as $values |
            (reduce ($values | to_entries[]) as $entry
                ($format; split($entry.key) | join($entry.value)) | fromjson) == $expected
        ' >/dev/null || fail_test "invalid rendered access log for $scenario ($missing)"
    done
done
printf 'Operations API configuration tests passed.\n'

# Exercise discovery and public probe semantics with no AWS credentials or sockets.
source "$REPOSITORY_ROOT/deploy.sh"
printf -v fixture_account '%012d' 0
fixture_secret_prefix="arn:aws:secretsmanager:us-west-2:$fixture_account:secret"
app_secret_arn="$fixture_secret_prefix:fixture-app-AbCd12"
signing_key_arn="$fixture_secret_prefix:fixture-key-DeFg34"
export GITHUB_CLIENT_ID=FixtureClient GITHUB_CLIENT_SECRET_ARN="$app_secret_arn"
export PASETO_SIGNING_KEY_SECRET_ARN="$signing_key_arn"
export GITHUB_OAUTH_CALLBACK_URL= GITHUB_BROWSER_REDIRECT_URIS= OPERATIONS_BROWSER_ORIGINS=
defaults="$(env -u SUBMISSION_THROTTLING_RATE_LIMIT -u SUBMISSION_THROTTLING_BURST_LIMIT \
    -u QUERY_THROTTLING_RATE_LIMIT -u QUERY_THROTTLING_BURST_LIMIT \
    bash -c 'source "$1/deploy.sh"; build_sam_parameter_overrides; printf "%s\n" "${SAM_PARAMETER_OVERRIDES[@]}"' \
    bash "$REPOSITORY_ROOT")"
for expected in SubmissionThrottlingRateLimit=200 SubmissionThrottlingBurstLimit=40 \
    QueryThrottlingRateLimit=600 QueryThrottlingBurstLimit=120
do
    contains_line "$defaults" "$expected"
done
deployment_parameters() (
    source "$REPOSITORY_ROOT/deploy.sh"
    parse_deployment_options --stack-name throttle-fixture --profile throttle-profile \
        --region us-west-2 "$@"
    validate_route_throttles
    validate_github_exchange_configuration
    DEPLOYMENT_PARAMETER_OVERRIDES=("EnableWireGuardGateway=true" "VpcId=vpc-00000001")
    build_sam_parameter_overrides
    printf '%s\n' "${SAM_PARAMETER_OVERRIDES[@]}"
    printf 'selection: %s %s %s\n' "$STACK_NAME" "$PROFILE" "$REGION"
)
overrides="$(SUBMISSION_THROTTLING_RATE_LIMIT=11.5 SUBMISSION_THROTTLING_BURST_LIMIT=22 \
    QUERY_THROTTLING_RATE_LIMIT=60.25 QUERY_THROTTLING_BURST_LIMIT=120 deployment_parameters)"
for expected in SubmissionThrottlingRateLimit=11.5 SubmissionThrottlingBurstLimit=22 \
    QueryThrottlingRateLimit=60.25 QueryThrottlingBurstLimit=120
do
    contains "$overrides" "$expected"
done
overrides="$(SUBMISSION_THROTTLING_RATE_LIMIT=11.5 SUBMISSION_THROTTLING_BURST_LIMIT=22 \
    QUERY_THROTTLING_RATE_LIMIT=60.25 QUERY_THROTTLING_BURST_LIMIT=120 deployment_parameters \
    --submission-throttling-rate-limit 12.5 --submission-throttling-burst-limit=30 \
    --query-throttling-rate-limit=75.25 --query-throttling-burst-limit 150)"
for expected in SubmissionThrottlingRateLimit=12.5 SubmissionThrottlingBurstLimit=30 \
    QueryThrottlingRateLimit=75.25 QueryThrottlingBurstLimit=150 \
    EnableWireGuardGateway=true VpcId=vpc-00000001 'selection: throttle-fixture throttle-profile us-west-2'
do
    contains "$overrides" "$expected"
done
for option in submission-throttling-rate-limit submission-throttling-burst-limit \
    query-throttling-rate-limit query-throttling-burst-limit
do
    for mode in --dev --cleanup; do
        if output="$(deployment_parameters "$mode" "--$option" 1 2>&1)"; then
            fail_test "accepted --$option in $mode mode"
        fi
        if [ "$mode" = --dev ]; then
            contains "$output" 'requires a full deployment'
        else
            contains "$output" 'accepts only profile, region, and stack selection'
        fi
    done
done
for option in submission-throttling-rate-limit query-throttling-rate-limit; do
    for invalid in -1 NaN '' 1e2; do
        if output="$(bash "$REPOSITORY_ROOT/deploy.sh" --dry-run "--$option=$invalid" 2>&1)"; then
            fail_test "accepted invalid rate: $invalid"
        fi
        if [ -n "$invalid" ]; then contains "$output" 'nonnegative decimal'; else contains "$output" 'empty value'; fi
    done
done
for option in submission-throttling-burst-limit query-throttling-burst-limit; do
    for invalid in -1 1.5 NaN ''; do
        if output="$(bash "$REPOSITORY_ROOT/deploy.sh" --dry-run "--$option=$invalid" 2>&1)"; then
            fail_test "accepted invalid burst: $invalid"
        fi
        if [ -n "$invalid" ]; then contains "$output" 'nonnegative integer'; else contains "$output" 'empty value'; fi
    done
done
for variable in SUBMISSION_THROTTLING_RATE_LIMIT SUBMISSION_THROTTLING_BURST_LIMIT \
    QUERY_THROTTLING_RATE_LIMIT QUERY_THROTTLING_BURST_LIMIT
do
    if output="$(env "$variable=" bash "$REPOSITORY_ROOT/deploy.sh" --dry-run 2>&1)"; then
        fail_test "accepted empty $variable"
    fi
    contains "$output" "$variable must be a nonnegative"
done
overrides="$(deployment_parameters --submission-throttling-rate-limit 0 --submission-throttling-burst-limit 0 \
    --query-throttling-rate-limit 0 --query-throttling-burst-limit 0)"
contains "$overrides" 'SubmissionThrottlingRateLimit=0'
contains "$overrides" 'QueryThrottlingBurstLimit=0'

overrides="$(deployment_parameters)"
absent "$overrides" 'EnableGitHubExchange='
contains_line "$overrides" 'GitHubClientId=FixtureClient'
contains_line "$overrides" "GitHubClientSecretArn=$app_secret_arn"
contains_line "$overrides" "PasetoSigningKeySecretArn=$signing_key_arn"
absent "$overrides" 'OperationsBrowserOrigins='
absent "$overrides" 'GitHubOAuthCallbackUrl='
absent "$overrides" 'GitHubBrowserRedirectUris'

callback='https://operations.example.test/auth/github/callback'
origins='https://app.example.test,https://other.example.test:8443'
registrations="$(cat <<'JSON'
["https://app.example.test/sign-in?next=ParameterKey=fixture,ParameterValue=one&label='demo'",
 "https://registered.example.test/return"]
JSON
)"
overrides="$(GITHUB_OAUTH_CALLBACK_URL="$callback" GITHUB_BROWSER_REDIRECT_URIS="$registrations" \
    OPERATIONS_BROWSER_ORIGINS="$origins" deployment_parameters)"
contains_line "$overrides" "GitHubOAuthCallbackUrl=$callback"
IFS= read -r registrations_argument <<'ARGUMENT'
ParameterKey=GitHubBrowserRedirectUris,ParameterValue='["https://app.example.test/sign-in?next=ParameterKey=fixture,ParameterValue=one&label=\'demo\'","https://registered.example.test/return"]'
ARGUMENT
contains_line "$overrides" "$registrations_argument"
contains_line "$overrides" "OperationsBrowserOrigins=$origins"

for invalid_callback in 'https://user:pass@app.example.test/return' \
    'https://@app.example.test/return' 'https://app.example.test/return#' \
    'https://app.example.test/return?static=one#section' 'https://app.example.test/return?code=value' \
    'https://app.example.test/return?static=one&state' 'https://app.example.test/return?%65rr%6Fr=denied' \
    'https://app.example.test/return?sta%74e=value' 'https://app.example.test/return?broken%2=value' \
    'https:///return' 'https://app.example.test:65536/return' $'https://app.example.test/return\n'
do
    invalid_registrations="$(jq -cn --arg url "$invalid_callback" '["https://app.example.test/return", $url]')"
    if output="$(GITHUB_OAUTH_CALLBACK_URL="$callback" GITHUB_BROWSER_REDIRECT_URIS="$invalid_registrations" \
        deployment_parameters 2>&1)"; then
        fail_test "accepted invalid app callback: $invalid_callback"
    fi
    contains "$output" 'GITHUB_BROWSER_REDIRECT_URIS must be'
done
punctuation_registrations='["https://app.example.test/@return?&next=code=one?state=two&&State=three&note=%23&","https://[::1]:8443/return"]'
overrides="$(GITHUB_OAUTH_CALLBACK_URL="$callback" GITHUB_BROWSER_REDIRECT_URIS="$punctuation_registrations" \
    deployment_parameters)"
contains_line "$overrides" "ParameterKey=GitHubBrowserRedirectUris,ParameterValue='$punctuation_registrations'"

# The CloudFormation parameter also excludes broad or path-based matches when
# the operator uses SAM without the deploy helper.
origin_pattern="$(sed -n "s/^    AllowedPattern: '\\(.*\\)'$/\\1/p" \
    <<<"$(template_section OperationsBrowserOrigins)")"
[[ "$origins" =~ $origin_pattern ]] || fail_test 'template rejects the configured origin list'
for invalid in '*' 'https://*' 'https://*.example.test' 'http://app.example.test' \
    'https://app.example.test/' 'https://app.example.test/path' \
    'https://app.example.test, https://other.example.test' 'https://app.example.test,'
do
    if [[ "$invalid" =~ $origin_pattern ]]; then fail_test 'template permits an invalid origin'; fi
    if output="$(OPERATIONS_BROWSER_ORIGINS="$invalid" \
        deployment_parameters 2>&1)"; then
        fail_test 'deploy helper permits an invalid origin'
    fi
    contains "$output" 'OPERATIONS_BROWSER_ORIGINS must be comma-separated HTTPS origins'
done
if output="$(GITHUB_BROWSER_REDIRECT_URIS="$registrations" \
    deployment_parameters 2>&1)"; then
    fail_test 'accepted app callback registration without the Operations callback'
fi
contains "$output" 'GITHUB_OAUTH_CALLBACK_URL must be'
if output="$(GITHUB_OAUTH_CALLBACK_URL="$callback" \
    deployment_parameters 2>&1)"; then
    fail_test 'accepted the Operations callback without app callback registration'
fi
contains "$output" 'GITHUB_BROWSER_REDIRECT_URIS must be'
overrides="$(OPERATIONS_BROWSER_ORIGINS="$origins" deployment_parameters)"
contains_line "$overrides" "OperationsBrowserOrigins=$origins"
absent "$overrides" 'GitHubOAuthCallbackUrl='
absent "$overrides" 'GitHubBrowserRedirectUris'
for variable in GITHUB_CLIENT_ID GITHUB_CLIENT_SECRET_ARN PASETO_SIGNING_KEY_SECRET_ARN; do
    if output="$(export "$variable="; deployment_parameters 2>&1)"; then
        fail_test "full deployment accepted missing $variable"
    fi
    contains "$output" "$variable must be"
done
if output="$(PASETO_SIGNING_KEY_SECRET_ARN='fixture-invalid-reference' deployment_parameters 2>&1)"; then
    fail_test 'full deployment accepted an invalid signing-key reference'
fi
contains "$output" 'PASETO_SIGNING_KEY_SECRET_ARN must be a complete Secrets Manager ARN'
absent "$output" 'fixture-invalid-reference'
if output="$(PASETO_SIGNING_KEY_SECRET_ARN="$app_secret_arn" deployment_parameters 2>&1)"; then
    fail_test 'full deployment accepted the same secret for both credentials'
fi
contains "$output" 'GitHub exchange requires two distinct secrets'
for option in --enable-github-exchange --disable-github-exchange; do
    if output="$(deployment_parameters "$option" 2>&1)"; then
        fail_test "accepted removed flag $option"
    fi
    contains "$output" "unknown option: $option"
done
printf 'Operations API deployment parameter tests passed.\n'
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/operations-api-test.XXXXXX")"
trap 'rm -rf -- "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/zig-out/bin"
printf '#!/usr/bin/env bash\nprintf "fixture-token\\n"\n' >"$TEST_DIR/zig-out/bin/paseto"
chmod +x "$TEST_DIR/zig-out/bin/paseto"
aws() {
    contains "$*" OperationsApiUrl
    absent "$*" IntakeFunctionUrl
    absent "$*" QueryFunctionUrl
    printf '%s\n' "${MOCK_ORIGIN:-https://operations.invalid/}"
}
STACK_NAME=fixture REGION=ca-central-1
resolve_operations_api_url
[ "$OPERATIONS_API_URL" = https://operations.invalid/ ] || fail_test 'wrong common origin'
for origin in None http://operations.invalid/ https://operations.invalid/prefix https://user@operations.invalid/ 'https://operations.invalid/?query'; do
    if (MOCK_ORIGIN="$origin" resolve_operations_api_url) >/dev/null 2>&1; then fail_test "accepted invalid origin: $origin"; fi
done
curl() {
    local method=GET token='' body='' url=''
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -X) method="$2"; shift ;;
            -H) token="$2"; shift ;;
            --data-binary) body="$2"; shift ;;
            -o|-w) shift ;;
            https://*) url="$1" ;;
        esac
        shift
    done
    printf '%s %s %s\n' "$method" "$url" "$body" >>"$TEST_DIR/probes"
    case "$method $url" in
        'POST https://operations.invalid/operations')
            if [ -z "$token" ]; then printf 401; else printf 400; fi ;;
        'GET https://operations.invalid/operations/00000000-0000-4000-8000-000000000000')
            if [ -z "$token" ]; then printf 401; else printf 404; fi ;;
        *) printf 404 ;;
    esac
}
(cd "$TEST_DIR"; check_operations_api)
probes="$(cat "$TEST_DIR/probes")"
[ "$(wc -l <"$TEST_DIR/probes" | tr -d ' ')" = 9 ] || fail_test 'missing API probe'
contains "$probes" 'POST https://operations.invalid/operations {}'
contains "$probes" 'GET https://operations.invalid/unsupported'
contains "$probes" 'POST https://operations.invalid/operations/00000000-0000-4000-8000-000000000000'
# A gateway-shaped response on a matching route must fail the authentication check.
curl() { printf 404; }
if (cd "$TEST_DIR"; check_operations_api) >/dev/null 2>&1; then fail_test 'accepted unmatched-route response as authentication evidence'; fi
printf 'Operations API discovery and probe tests passed.\n'

cat >"$TEST_DIR/processed-template.json" <<'JSON'
{
  "TemplateBody": {
    "Conditions": {
      "OwnLedgerCounterTable": {"Fn::Equals": [{"Ref":"ExistingLedgerCounterTableName"}, ""]}
    },
    "Resources": {
      "OperationsTable": {"Type":"AWS::DynamoDB::Table", "Properties":{
        "AttributeDefinitions":[{"AttributeName":"id","AttributeType":"S"}],
        "KeySchema":[{"AttributeName":"id","KeyType":"HASH"}],
        "TimeToLiveSpecification":{"AttributeName":"expires_at","Enabled":true}}},
      "SeatEventsTable": {"Type":"AWS::DynamoDB::Table", "Properties":{
        "AttributeDefinitions":[{"AttributeName":"tenant","AttributeType":"S"},{"AttributeName":"event_id","AttributeType":"S"}],
        "KeySchema":[{"AttributeName":"tenant","KeyType":"HASH"},{"AttributeName":"event_id","KeyType":"RANGE"}]}},
      "LedgerCounterTable": {"Type":"AWS::DynamoDB::Table", "Condition":"OwnLedgerCounterTable", "Properties":{
        "AttributeDefinitions":[{"AttributeName":"counter_id","AttributeType":"S"}],
        "KeySchema":[{"AttributeName":"counter_id","KeyType":"HASH"}]}},
      "PendingSignInTable": {"Type":"AWS::DynamoDB::Table",
        "DeletionPolicy":"Delete", "Properties":{
        "AttributeDefinitions":[{"AttributeName":"id","AttributeType":"S"}],
        "KeySchema":[{"AttributeName":"id","KeyType":"HASH"}],
        "TimeToLiveSpecification":{"AttributeName":"expires_at","Enabled":true}}},
      "SeatReservationProcessor": {"Properties":{"Environment":{"Variables":{
        "LEDGER_COUNTER_TABLE_NAME":{"Fn::If":["OwnLedgerCounterTable",{"Ref":"LedgerCounterTable"},{"Ref":"ExistingLedgerCounterTableName"}]},
        "LEDGER_COUNTER_ID":{"Ref":"LedgerCounterId"},
        "EVENTS_TABLE_NAME":{"Ref":"SeatEventsTable"}}}}},
      "SeatReservationCompletionProcessor": {"Properties":{"Environment":{"Variables":{
        "EVENTS_TABLE_NAME":{"Ref":"SeatEventsTable"}, "OPERATIONS_TABLE_NAME":{"Ref":"OperationsTable"}}}}}
    },
    "Outputs": {
      "LedgerCounterTableName":{"Value":{"Fn::If":["OwnLedgerCounterTable",{"Ref":"LedgerCounterTable"},{"Ref":"ExistingLedgerCounterTableName"}]}},
      "LedgerCounterId":{"Value":{"Ref":"LedgerCounterId"}}
    }
  }
}
JSON
printf '#!/bin/bash\n[ "${!#}" = read ]\n' >"$TEST_DIR/ledger-counter.sh"
chmod +x "$TEST_DIR/ledger-counter.sh"

mock_table_removal() (
    local table="$1" fixture_changeset_arn
    fixture_changeset_arn="arn:aws:cloudformation:ca-central-1:$fixture_account:changeSet/fixture/fixture-id"
    parse_deployment_options --stack-name fixture
    sam() {
        contains "$*" 'deploy '
        contains "$*" ' --no-execute-changeset '
        printf 'Changeset created successfully. %s\n' "$fixture_changeset_arn"
    }
    aws() {
        case "$1 $2" in
            'cloudformation describe-stacks')
                cat <<'JSON'
{"Stacks":[{"StackStatus":"UPDATE_COMPLETE","Outputs":[
  {"OutputKey":"LedgerCounterTableName","OutputValue":"fixture-counter"},
  {"OutputKey":"LedgerCounterId","OutputValue":"global"}],"Parameters":[]}]}
JSON
                ;;
            'cloudformation describe-stack-resource') printf 'fixture-counter\n' ;;
            'cloudformation describe-change-set')
                contains "$*" "--change-set-name $fixture_changeset_arn"
                jq -n --arg id "$fixture_changeset_arn" --arg table "$table" '{
                    ChangeSetId:$id, StackName:"fixture", Status:"CREATE_COMPLETE", ExecutionStatus:"AVAILABLE",
                    Parameters:[{ParameterKey:"LedgerCounterId",ParameterValue:"global"},
                        {ParameterKey:"ExistingLedgerCounterTableName",ParameterValue:""}],
                    Changes:[{Type:"Resource", ResourceChange:{
                        ResourceType:"AWS::DynamoDB::Table", LogicalResourceId:$table, Action:"Remove"}}]
                }'
                ;;
            'cloudformation get-template')
                contains "$*" "--change-set-name $fixture_changeset_arn"
                cat processed-template.json
                ;;
            'cloudformation execute-change-set')
                contains "$*" "--change-set-name $fixture_changeset_arn"
                printf 'execute\n' >>change-set-calls
                ;;
            'cloudformation wait')
                [ "$3" = stack-update-complete ] || fail_test 'expected stack update waiter'
                printf 'wait\n' >>change-set-calls
                ;;
            *) fail_test "unexpected AWS call: $*" ;;
        esac
    }
    cd "$TEST_DIR"
    deploy_stack_phase 'Deploying stack'
)

: >"$TEST_DIR/change-set-calls"
for table in OperationsTable SeatEventsTable LedgerCounterTable PendingSignInTable; do
    if output="$(mock_table_removal "$table" 2>&1)"; then
        fail_test "permitted unexpected table removal: $table"
    fi
    [[ "$output" == *'refusing unsafe or ambiguous change set'* ]] ||
        fail_test "unexpected result for removal of $table: $output"
    [ ! -s "$TEST_DIR/change-set-calls" ] || fail_test 'unsafe change set executed'
done
printf 'Table removal change-set tests passed.\n'
