#!/usr/bin/env bash
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/deploy-sam-test.XXXXXX")"
trap 'rm -rf -- "$TEST_DIR"' EXIT
cp "$REPOSITORY_ROOT/deploy.sh" "$TEST_DIR/deploy.sh"

fail_test() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
contains() { [[ "$1" == *"$2"* ]] || fail_test "missing: $2"; }

unset SUBMISSION_THROTTLING_RATE_LIMIT SUBMISSION_THROTTLING_BURST_LIMIT \
    QUERY_THROTTLING_RATE_LIMIT QUERY_THROTTLING_BURST_LIMIT
export PASETO_PUBLIC_KEY='' PASETO_PRIVATE_KEY='' GITHUB_CLIENT_ID='' PROFILE=fixture
source "$TEST_DIR/deploy.sh"

fixture_account='000000000000'
fixture_changeset="arn:aws:cloudformation:ca-central-1:$fixture_account:changeSet/fixture/fixture-id"
fixture_code_bucket='fixture-code'
fixture_function_ids='["AuthenticationFunction","IntakeFunction","QueryFunction","SeatReservationCompletionProcessor","SeatReservationProcessor","TigerBeetleCompletionProcessor","TigerBeetleProcessor"]'
fixture_changeset_resource='AWS::ApiGatewayV2::Stage'
fixture_empty_changeset=0
fixture_expected_overrides='{"SubmissionThrottlingRateLimit":"500","QueryThrottlingRateLimit":"1500","FixtureExistingSetting":"new string, ParameterKey=fixture","FixtureClearedSetting":""}'

write_fixture_template() {
    local function_ids="$1" post_rate="$2" query_rate="$3" existing="$4" cleared="$5" logical_id
    cat <<EOF
Transform: AWS::Serverless-2016-10-31
Parameters:
  SubmissionThrottlingRateLimit:
    Type: Number
    Default: $post_rate
  QueryThrottlingRateLimit:
    Type: Number
    Default: $query_rate
  FixtureExistingSetting:
    Type: String
    Default: "$existing"
  FixtureClearedSetting:
    Type: String
    Default: "$cleared"
  FixtureNewSetting:
    Type: String
    Default: "new parameter"
Resources:
  OperationsApi:
    Type: AWS::Serverless::HttpApi
    Properties:
      RouteSettings:
        POST /operations:
          ThrottlingRateLimit: !Ref SubmissionThrottlingRateLimit
          DetailedMetricsEnabled: true
  OtherResource:
    Type: Custom::Example
    Properties:
      CodeUri: "custom property"
EOF
    for logical_id in $(jq -r '.[]' <<<"$function_ids"); do
        cat <<EOF
  $logical_id:
    Type: AWS::Serverless::Function
    Properties:
      CodeUri: zig-out/packages/$logical_id.zip
      Handler: bootstrap
      Runtime: provided.al2023
      Environment:
        Variables:
          FIXTURE_EXISTING_SETTING: !Ref FixtureExistingSetting
EOF
    done
}

write_fixture_template "$fixture_function_ids" 500 1500 'new string, ParameterKey=fixture' '' \
    >"$TEST_DIR/template.yaml"
printf '[profile fixture]\nregion = ca-central-1\n' >"$TEST_DIR/aws-config"
printf '[fixture]\naws_access_key_id = fixture\naws_secret_access_key = fixture\n' >"$TEST_DIR/aws-credentials"
printf '{"lastVersionCheck":%s}\n' "$(date +%s)" >"$TEST_DIR/metadata.json"

aws() {
    case "$1 $2 $3" in
        'sso login --profile') ;;
        'cloudformation describe-stacks --stack-name')
            printf '%s\n' '{"Stacks":[{"StackStatus":"UPDATE_COMPLETE","Outputs":[{"OutputKey":"LedgerCounterTableName","OutputValue":"fixture-counter"},{"OutputKey":"LedgerCounterId","OutputValue":"custom"}],"Parameters":[{"ParameterKey":"LedgerCounterId","ParameterValue":"custom"},{"ParameterKey":"ExistingLedgerCounterTableName","ParameterValue":"fixture-counter"}]}]}'
            ;;
        'cloudformation get-template --stack-name')
            contains "$*" '--template-stage Processed'
            jq -cn --argjson ids "$fixture_function_ids" --arg code_bucket "$fixture_code_bucket" '{
                TemplateBody: ({Parameters:{
                    SubmissionThrottlingRateLimit:{Default:"40"}, QueryThrottlingRateLimit:{Default:120},
                    SubmissionThrottlingBurstLimit:{Default:40}, QueryThrottlingBurstLimit:{Default:"120"},
                    FixtureExistingSetting:{Default:"old string"}, FixtureClearedSetting:{Default:"remove this"}
                }, Resources: ($ids | map({key:., value:{
                    Type:"AWS::Lambda::Function", Properties:{Code:{S3Bucket:$code_bucket,S3Key:(.+".zip"),S3ObjectVersion:"fixture-version"}}
                }}) | from_entries)} | tojson)
            }'
            ;;
        'cloudformation describe-change-set --change-set-name')
            contains "$*" "$fixture_changeset"
            jq -cn --arg id "$fixture_changeset" --arg type "$fixture_changeset_resource" '{
                ChangeSetId:$id, StackName:"fixture", Status:"CREATE_COMPLETE", ExecutionStatus:"AVAILABLE",
                Parameters:[{ParameterKey:"LedgerCounterId",ParameterValue:"custom"},
                    {ParameterKey:"ExistingLedgerCounterTableName",ParameterValue:"fixture-counter"}],
                Changes:[{Type:"Resource", ResourceChange:{ResourceType:$type, Action:"Modify", Replacement:"False"}}]
            }'
            ;;
        'cloudformation execute-change-set --change-set-name')
            contains "$*" "$fixture_changeset"
            printf 'execute\n' >>"$TEST_DIR/calls"
            ;;
        'cloudformation wait stack-update-complete')
            printf 'wait\n' >>"$TEST_DIR/calls"
            ;;
        *) fail_test "unexpected AWS call: $1 $2 $3" ;;
    esac
}

sam() {
    if [ "$1" = package ]; then
        contains "$*" '--s3-bucket fixture-code'
        contains "$*" '--use-json'
        printf 'package\n' >>"$TEST_DIR/package-calls"
        AWS_CONFIG_FILE="$TEST_DIR/aws-config" AWS_SHARED_CREDENTIALS_FILE="$TEST_DIR/aws-credentials" \
            AWS_EC2_METADATA_DISABLED=true SAM_CLI_TELEMETRY=0 __SAM_CLI_APP_DIR="$TEST_DIR" \
            command sam "$@"
        return
    fi
    [ "$1" = deploy ] || fail_test "unexpected SAM command: $1"
    contains "$*" ' --no-execute-changeset '
    contains "$*" ' --stack-name fixture '
    [ "$2" = --template-file ] || fail_test 'missing staged template'
    cp "$3" "$TEST_DIR/submitted.json"
    while [ "$#" -gt 0 ] && [ "$1" != --config-file ]; do shift; done
    [ "$#" -eq 2 ] || fail_test 'expected only the generated SAM config for parameter overrides'
    jq -e --argjson expected "$fixture_expected_overrides" '
        .default.deploy.parameters.parameter_overrides == ($expected | map_values("\u0027" + . + "\u0027"))
    ' "$2" >/dev/null || fail_test "expected parameter overrides '$fixture_expected_overrides'"
    cp "$2" "$TEST_DIR/submitted-config.yaml"
    if [ "$fixture_empty_changeset" -eq 1 ]; then
        printf 'No changes to deploy. Stack fixture is up to date\n'
    else
        printf 'Changeset created successfully. %s\n' "$fixture_changeset"
    fi
}

inspect_deployment_template() {
    [ "$1" = "$fixture_changeset" ] || fail_test 'inspected the wrong change set'
    printf 'inspect-template\n' >>"$TEST_DIR/calls"
}

zig() { fail_test 'template-only update called Zig'; }

run_sam() (
    run_deployment --sam --stack-name fixture "$@"
)

if ! output="$(fixture_changeset_resource='AWS::Lambda::Function' run_sam 2>&1)"; then
    fail_test "Lambda configuration update failed: $output"
fi
[ "$(cat "$TEST_DIR/calls")" = $'inspect-template\nexecute\nwait' ] ||
    fail_test 'expected template inspection, execution, then the stack waiter'

jq -e --argjson ids "$fixture_function_ids" '
    .Resources |
    ([to_entries[] | select(.value.Type == "AWS::Serverless::Function") | .key] | sort == $ids) and
    (.OperationsApi.Properties.RouteSettings["POST /operations"] == {
        ThrottlingRateLimit:{Ref:"SubmissionThrottlingRateLimit"}, DetailedMetricsEnabled:true
    }) and (.OtherResource.Properties.CodeUri == "custom property") and
    (.TigerBeetleProcessor.Properties.Environment.Variables.FIXTURE_EXISTING_SETTING ==
        {Ref:"FixtureExistingSetting"})
' "$TEST_DIR/submitted.json" >/dev/null
jq -e --argjson ids "$fixture_function_ids" '
    .Resources as $resources |
    all($ids[]; . as $id | $resources[$id].Properties.CodeUri ==
        {Bucket:"fixture-code", Key:($id + ".zip"), Version:"fixture-version"})
' "$TEST_DIR/submitted.json" >/dev/null

: >"$TEST_DIR/calls"
run_sam --dry-run
[ "$(cat "$TEST_DIR/calls")" = inspect-template ] || fail_test 'dry run executed a change set'

: >"$TEST_DIR/calls"
fixture_empty_changeset=1 run_sam
[ ! -s "$TEST_DIR/calls" ] || fail_test 'an empty change set reached execution'

for blocked_resource in AWS::Lambda::Version AWS::Lambda::Alias \
    AWS::Lambda::LayerVersion AWS::CloudFormation::Stack; do
    : >"$TEST_DIR/calls"
    if output="$(fixture_changeset_resource="$blocked_resource" run_sam 2>&1)"; then
        fail_test "allowed a $blocked_resource update"
    fi
    contains "$output" 'Lambda releases or nested stacks'
    [ ! -s "$TEST_DIR/calls" ] || fail_test 'blocked change set reached execution'
done

: >"$TEST_DIR/calls"
: >"$TEST_DIR/package-calls"
if output="$(fixture_function_ids='["IntakeFunction"]' run_sam 2>&1)"; then
    fail_test 'allowed functions without deployed code artifacts'
fi
contains "$output" 'artifacts'
[ ! -s "$TEST_DIR/calls" ] || fail_test 'missing artifacts reached change-set execution'
[ ! -s "$TEST_DIR/package-calls" ] || fail_test 'missing artifacts reached SAM packaging'

for incompatible in --dev --cleanup --use-local-libs --query-function-name=changed; do
    if output="$(run_sam "$incompatible" 2>&1)"; then
        fail_test "accepted $incompatible in SAM template-only mode"
    fi
    contains "$output" --sam
done

fixture_expected_overrides="$(jq -c '.SubmissionThrottlingRateLimit = "600"' <<<"$fixture_expected_overrides")" \
    run_sam --submission-throttling-rate-limit=600

write_fixture_template "$fixture_function_ids" 40 '"120.0"' 'old string' 'remove this' \
    >"$TEST_DIR/template.yaml"
fixture_expected_overrides='{}' run_sam

printf 'SAM template-only deployment tests passed.\n'
