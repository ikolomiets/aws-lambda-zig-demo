#!/usr/bin/env bash
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/deploy-packaging-test.XXXXXX")"
trap 'rm -rf -- "$TEST_TMP_DIR"' EXIT

fail_test() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

# Run the deployment entry point in an isolated checkout so its artifact cleanup
# and working-directory changes cannot affect real build outputs.
mkdir -p "$TEST_TMP_DIR/repo" "$TEST_TMP_DIR/aws-lambda-zig/src"
cp "$REPOSITORY_ROOT/deploy.sh" "$TEST_TMP_DIR/repo/"
touch "$TEST_TMP_DIR/aws-lambda-zig/build.zig.zon" \
    "$TEST_TMP_DIR/aws-lambda-zig/src/root.zig"

cat >"$TEST_TMP_DIR/driver.sh" <<'BASH'
set -euo pipefail
source "$1/repo/deploy.sh"
MOCK_LOG="$1/calls.log"
MOCK_PACKAGE_STATUS="$2"
AUTH_ARN_CASE="${MOCK_AUTH_ARN_CASE:-explicit}"
shift 2
PASETO_PUBLIC_KEY=mock-public-key
GITHUB_CLIENT_ID= GITHUB_CLIENT_SECRET_ARN= PASETO_SIGNING_KEY_SECRET_ARN=
GITHUB_OAUTH_CALLBACK_URL= GITHUB_BROWSER_REDIRECT_URIS= OPERATIONS_BROWSER_ORIGINS=
if [[ " $* " != *' --dev '* ]]; then
    printf -v fixture_account '%012d' 0
    GITHUB_CLIENT_ID=FixtureClient
    GITHUB_CLIENT_SECRET_ARN="arn:aws:secretsmanager:$REGION:$fixture_account:secret:fixture-app-AbCd12"
    PASETO_SIGNING_KEY_SECRET_ARN="arn:aws:secretsmanager:$REGION:$fixture_account:secret:fixture-key-DeFg34"
    case "$AUTH_ARN_CASE" in
        github-from-stack) GITHUB_CLIENT_SECRET_ARN= ;;
        signing-from-stack) PASETO_SIGNING_KEY_SECRET_ARN= ;;
        explicit) ;;
        *) GITHUB_CLIENT_SECRET_ARN= PASETO_SIGNING_KEY_SECRET_ARN= ;;
    esac
fi
LOCAL_AWS_LAMBDA_ROOT=../aws-lambda-zig
export ZIG_GLOBAL_CACHE_DIR=inherited-global-cache

need_command() { printf 'need:%s\n' "$1" >>"$MOCK_LOG"; }
prepare_aws_sso_session() { printf 'sso-ready\n' >>"$MOCK_LOG"; }
ensure_stack_not_in_progress() { printf 'check-stack-status\n' >>"$MOCK_LOG"; }
validate_existing_intake_name() { printf 'inspect-existing-intake\n' >>"$MOCK_LOG"; }
invoke_deployment_controller() { :; }
aws() {
    if [ "$1 $2" = 'cloudformation describe-stacks' ] &&
        [[ "$*" == *'SeatReservationCompletionProcessorName'*'AuthenticationFunctionName'* ]]; then
        printf 'inspect-development-functions\n' >>"$MOCK_LOG"
        printf '2\t%s\n' "${MOCK_AUTHENTICATION_OUTPUT_COUNT:-1}"
        return
    fi
    if [ "$1 $2" = 'cloudformation describe-stacks' ] &&
        [[ "$*" == *GitHubClientSecretArn*PasetoSigningKeySecretArn* ]]; then
        grep -Fxq sso-ready "$MOCK_LOG" || exit 92
        [[ "$*" == *'--stack-name arn-fixture '* && "$*" == *'--profile arn-profile '* &&
            "$*" == *'--region us-west-2'* ]] || exit 93
        printf 'inspect-authentication-arns\n' >>"$MOCK_LOG"
        local prefix="arn:aws:secretsmanager:$REGION:$fixture_account:secret"
        case "$AUTH_ARN_CASE" in
            missing-stack | dry-run-missing-stack)
                printf 'Stack with id arn-fixture does not exist\n' >&2; return 1 ;;
            denied) printf 'AccessDenied: fixture-private-diagnostic\n' >&2; return 1 ;;
            missing-parameter)
                printf '[{"ParameterKey":"GitHubClientSecretArn","ParameterValue":"%s:stack-app-AbCd12"}]\n' "$prefix"
                return ;;
            wrong-region)
                printf '[{"ParameterKey":"GitHubClientSecretArn","ParameterValue":"%s:stack-app-AbCd12"},{"ParameterKey":"PasetoSigningKeySecretArn","ParameterValue":"%s:stack-key-DeFg34"}]\n' \
                    "$prefix" "${prefix/$REGION/ca-central-1}"
                return ;;
        esac
        printf '[{"ParameterKey":"PasetoSigningKeySecretArn","ParameterValue":"%s:stack-key-DeFg34"},{"ParameterKey":"GitHubClientSecretArn","ParameterValue":"%s:stack-app-AbCd12"}]\n' \
            "$prefix" "$prefix"
        return
    fi
    printf 'unexpected AWS call\n' >&2
    exit 90
}
zip() { printf 'unexpected shell packaging\n' >&2; exit 91; }
zig() {
    [ "$1" != version ] || { printf '%s\n' "${MOCK_ZIG_VERSION:-0.17.1}"; return; }
    for argument in "$@"; do
        case "$argument" in
            --global-cache-dir|--global-cache-dir=*)
                printf 'error: unrecognized argument: --global-cache-dir\n' >&2
                return 1
                ;;
        esac
    done
    printf 'zig:%s\n' "$*" >>"$MOCK_LOG"
    printf 'zig-global-cache:%s:%s\n' "$2" "${ZIG_GLOBAL_CACHE_DIR:-}" >>"$MOCK_LOG"
    if [ "$2" != package ]; then
        printf 'unexpected deployment build phase: %s\n' "$2" >&2
        return 43
    fi
    if [ "$2" = package ]; then
        [ "$MOCK_PACKAGE_STATUS" -eq 0 ] || return "$MOCK_PACKAGE_STATUS"
        mkdir -p zig-out/packages
        for archive in intake-lambda query-lambda authentication-lambda tiger-beetle-processor \
            tiger-beetle-completion-processor seat-reservation-processor \
            seat-reservation-completion-processor
        do
            printf 'mock archive\n' >"zig-out/packages/$archive.zip"
        done
    fi
}
file() {
    printf 'file:%s\n' "$*" >>"$MOCK_LOG"
    case "$1" in
        zig-out/bin/tiger_beetle_processor/bootstrap) linkage='dynamically linked' ;;
        *) linkage='statically linked' ;;
    esac
    printf '%s: ELF 64-bit LSB executable, ARM aarch64, %s, stripped\n' "$1" "$linkage"
}
unzip() {
    printf 'unzip:%s\n' "$*" >>"$MOCK_LOG"
    printf 'bootstrap\n'
}
sam() {
    printf 'sam:%s\n' "$*" >>"$MOCK_LOG"
    # Successful sync is the boundary of this packaging test. Post-sync cloud
    # summaries are covered separately and must not contact AWS here.
    [ "$1" != sync ] || exit 0
}
deploy_stack_and_resolve_controller_outputs() {
    build_sam_parameter_overrides
    printf '%s\n' "${SAM_PARAMETER_OVERRIDES[@]}" |
        grep -E '^(GitHubClientSecretArn|PasetoSigningKeySecretArn)=' >>"$MOCK_LOG"
    printf 'deploy\n' >>"$MOCK_LOG"
    exit 0
}
run_deployment "$@"
BASH

for mode in full dev; do
    mode_args=(--no-url-check)
    cache_suffix=deploy
    if [ "$mode" = dev ]; then
        mode_args+=(--dev)
        cache_suffix=dev
    fi
    for dry_run in yes no; do
        dry_args=(--use-local-libs)
        [ "$dry_run" != yes ] || dry_args+=(--dry-run)
        for failure_step in none package; do
            package_status=0
            expected_status=0
            case "$failure_step" in
                package) package_status=42; expected_status=42 ;;
            esac
            : >"$TEST_TMP_DIR/calls.log"
            status=0
            bash "$TEST_TMP_DIR/driver.sh" "$TEST_TMP_DIR" "$package_status" \
                "${mode_args[@]}" "${dry_args[@]}" \
                >"$TEST_TMP_DIR/output.log" 2>&1 || status=$?
            [ "$status" -eq "$expected_status" ] || {
                cat "$TEST_TMP_DIR/output.log" >&2
                fail_test "$mode dry=$dry_run $failure_step: expected $expected_status, received $status"
            }
            calls="$(cat "$TEST_TMP_DIR/calls.log")"
            expected="zig:build package --cache-dir .zig-cache-$cache_suffix --fork=../aws-lambda-zig --release -Darch=arm"
            [ "$(grep -Fxc "$expected" "$TEST_TMP_DIR/calls.log")" -eq 1 ] ||
                fail_test "expected exactly one package build with cache/fork options: $calls"
            actual_steps="$(sed -n 's/^zig:build \([^ ]*\).*/\1/p' "$TEST_TMP_DIR/calls.log")"
            [ "$actual_steps" = package ] ||
                fail_test "$mode $failure_step: unexpected build sequence: $calls"
            grep -Fxq "zig-global-cache:package:.zig-global-cache-$cache_suffix" "$TEST_TMP_DIR/calls.log" ||
                fail_test "$mode package did not receive its global cache directory"
            [[ "$calls" != *'need:zip'* ]] || fail_test "zip is still required"
            if [ "$expected_status" -ne 0 ]; then
                if grep -Eq '^(file:|unzip:|sam:|deploy$)' "$TEST_TMP_DIR/calls.log"; then
                    fail_test "$failure_step failure did not stop validation/deployment: $calls"
                fi
                continue
            fi
            [ "$(grep -c '^unzip:-Z1 zig-out/packages/.*\.zip$' "$TEST_TMP_DIR/calls.log")" -eq 7 ] ||
                fail_test "deployment did not validate seven packages"
            grep -Fxq 'file:zig-out/bin/authentication/bootstrap' "$TEST_TMP_DIR/calls.log" ||
                fail_test "deployment skipped authentication bootstrap validation"
            grep -Fxq 'unzip:-Z1 zig-out/packages/authentication-lambda.zip' "$TEST_TMP_DIR/calls.log" ||
                fail_test "deployment skipped authentication archive validation"
            if [ "$mode" = dev ]; then
                [[ "$calls" != *'sam:validate '* ]] ||
                    fail_test "development mode ran SAM validation"
            else
                [[ "$calls" == *'sam:validate --template-file '* && "$calls" == *'sam:validate --lint '* ]] ||
                    fail_test "full mode skipped SAM validation"
            fi
            if [ "$dry_run" = yes ]; then
                [[ "$calls" != *'sam:sync '* && "$calls" != *$'\ndeploy' ]] ||
                    fail_test "dry run attempted deployment"
                [[ "$calls" != *sso-ready* && "$calls" != *inspect-authentication-arns* ]] ||
                    fail_test 'dry run with complete inputs contacted AWS'
            elif [ "$mode" = dev ]; then
                [[ "$calls" == *'sam:sync '* ]] || fail_test "development mode skipped sync"
            else
                [[ "$calls" == *$'\ndeploy' ]] || fail_test "full mode skipped deployment"
            fi
        done
    done
done

for auth_arn_case in explicit stack github-from-stack signing-from-stack \
    missing-stack missing-parameter wrong-region denied dry-run dry-run-missing-stack; do
    : >"$TEST_TMP_DIR/calls.log"
    arn_args=(--no-url-check --stack-name arn-fixture --profile arn-profile --region us-west-2)
    case "$auth_arn_case" in dry-run*) arn_args+=(--dry-run) ;; esac
    status=0
    REGION=us-west-2 MOCK_AUTH_ARN_CASE="$auth_arn_case" \
        bash "$TEST_TMP_DIR/driver.sh" "$TEST_TMP_DIR" 0 "${arn_args[@]}" \
        >"$TEST_TMP_DIR/output.log" 2>&1 || status=$?
    calls="$(cat "$TEST_TMP_DIR/calls.log")"
    case "$auth_arn_case" in
        explicit)
            [[ "$calls" != *inspect-authentication-arns* ]] || fail_test 'unexpected stack ARN lookup' ;;
        *)
            [ "$(grep -Fxc inspect-authentication-arns "$TEST_TMP_DIR/calls.log")" -eq 1 ] ||
                fail_test "$auth_arn_case: expected one stack ARN lookup" ;;
    esac
    case "$auth_arn_case" in
        dry-run*)
            [[ "$calls" != *check-stack-status* && "$calls" != *inspect-existing-intake* &&
                "$calls" != *'sam:sync '* && "$calls" != *$'\ndeploy' ]] ||
                fail_test "$auth_arn_case: reached a live deployment step" ;;
    esac
    case "$auth_arn_case" in
        missing-stack | dry-run-missing-stack) expected='GITHUB_CLIENT_SECRET_ARN must be a complete' ;;
        missing-parameter | wrong-region) expected='PASETO_SIGNING_KEY_SECRET_ARN must be a complete' ;;
        denied) expected='could not read authentication secret ARN references from stack' ;;
        *) expected='' ;;
    esac
    if [ -n "$expected" ]; then
        [ "$status" -ne 0 ] && [[ "$calls" != *'zig:build '* ]] ||
            fail_test "$auth_arn_case: invalid configuration reached packaging"
        grep -Fq "$expected" "$TEST_TMP_DIR/output.log" || fail_test "$auth_arn_case: missing diagnostic"
        if grep -Fq 'fixture-private-diagnostic' "$TEST_TMP_DIR/output.log"; then
            fail_test "$auth_arn_case: exposed raw AWS diagnostic"
        fi
        continue
    fi
    [ "$status" -eq 0 ] || fail_test "$auth_arn_case: deployment failed"
    if [ "$auth_arn_case" = dry-run ]; then
        [[ "$calls" == *'zig:build package '* && "$calls" == *'sam:validate --lint '* ]] ||
            fail_test 'dry run with stack ARNs skipped packaging or validation'
        continue
    fi
    github_name=stack-app
    signing_name=stack-key
    case "$auth_arn_case" in
        explicit) github_name=fixture-app; signing_name=fixture-key ;;
        github-from-stack) signing_name=fixture-key ;;
        signing-from-stack) github_name=fixture-app ;;
    esac
    grep -Eq "^GitHubClientSecretArn=arn:aws:secretsmanager:us-west-2:[0-9]{12}:secret:$github_name-AbCd12$" \
        "$TEST_TMP_DIR/calls.log" || fail_test "$auth_arn_case: wrong GitHub ARN override"
    grep -Eq "^PasetoSigningKeySecretArn=arn:aws:secretsmanager:us-west-2:[0-9]{12}:secret:$signing_name-DeFg34$" \
        "$TEST_TMP_DIR/calls.log" || fail_test "$auth_arn_case: wrong PASETO ARN override"
done

for authentication_output_count in 0 1 2; do
    : >"$TEST_TMP_DIR/calls.log"
    status=0
    MOCK_AUTHENTICATION_OUTPUT_COUNT="$authentication_output_count" \
        bash "$TEST_TMP_DIR/driver.sh" "$TEST_TMP_DIR" 0 --dev --no-url-check \
        >"$TEST_TMP_DIR/output.log" 2>&1 || status=$?
    calls="$(cat "$TEST_TMP_DIR/calls.log")"
    [[ "$calls" == *inspect-development-functions* ]] ||
        fail_test 'code update skipped deployed function discovery'
    if [ "$authentication_output_count" -ne 1 ]; then
        [ "$status" -eq 1 ] && [[ "$calls" != *'zig:build '* && "$calls" != *'sam:sync '* ]] ||
            fail_test 'missing or ambiguous authentication outputs reached code update'
        grep -Fq 'requires a full deployment with the Authentication Lambda' "$TEST_TMP_DIR/output.log" ||
            fail_test 'code update did not report the required Authentication Lambda'
        continue
    fi
    [ "$status" -eq 0 ] || {
        cat "$TEST_TMP_DIR/output.log" >&2
        fail_test 'code update failed'
    }
    resource_ids="$(sed -n 's/^sam:sync .*--no-dependency-layer //p' "$TEST_TMP_DIR/calls.log")"
    expected='--resource-id IntakeFunction --resource-id QueryFunction'
    expected+=' --resource-id TigerBeetleProcessor --resource-id TigerBeetleCompletionProcessor'
    expected+=' --resource-id SeatReservationProcessor --resource-id SeatReservationCompletionProcessor'
    expected+=' --resource-id AuthenticationFunction'
    [ "$resource_ids" = "$expected" ] ||
        fail_test "code update selected the wrong function set: $resource_ids"
done

for zig_version in 0.17.0 0.17.1 0.17.42; do
    : >"$TEST_TMP_DIR/calls.log"
    MOCK_ZIG_VERSION="$zig_version" bash "$TEST_TMP_DIR/driver.sh" "$TEST_TMP_DIR" 0 \
        --dev --dry-run >"$TEST_TMP_DIR/output.log" 2>&1 || {
        cat "$TEST_TMP_DIR/output.log" >&2
        fail_test "supported Zig $zig_version was rejected"
    }
    grep -q '^zig:build package ' "$TEST_TMP_DIR/calls.log" ||
        fail_test "supported Zig $zig_version did not reach packaging"
done

for zig_version in 0.16.0 0.18.0 1.17.1; do
    : >"$TEST_TMP_DIR/calls.log"
    status=0
    MOCK_ZIG_VERSION="$zig_version" bash "$TEST_TMP_DIR/driver.sh" "$TEST_TMP_DIR" 0 \
        --dev --dry-run >"$TEST_TMP_DIR/output.log" 2>&1 || status=$?
    [ "$status" -eq 1 ] || fail_test "unsupported Zig $zig_version was accepted"
    grep -Fq 'Lambda builds require Zig 0.17.x' "$TEST_TMP_DIR/output.log" ||
        fail_test "unsupported Zig $zig_version did not report the version requirement"
    if grep -q '^zig:build ' "$TEST_TMP_DIR/calls.log"; then
        fail_test "unsupported Zig $zig_version reached the build"
    fi
done

printf 'PASS: deployment packaging regression tests\n'
