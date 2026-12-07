#!/usr/bin/env bash
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/publish-openapi-test.XXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT
mkdir "$work_dir/bin" "$work_dir/schemas"
cp "$repo/publish-openapi-schemas.sh" "$work_dir/"
cp "$repo"/schemas/*.json "$work_dir/schemas/"
export MOCK_DIR="$work_dir" AWS_REGION=ca-central-1
export PATH="$work_dir/bin:$PATH"
cd "$work_dir"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
cat >bin/aws <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
service=$1 action=$2
shift 2
if [[ "$service $action" == 'cloudfront wait' ]]; then
    [[ $1 == invalidation-completed ]]
    shift
fi
[[ $1 == --region && $2 == ca-central-1 ]]
shift 2
printf '%s %s %s\n' "$service" "$action" "$*" >>"$MOCK_DIR/calls"
case "$service $action" in
    'cloudformation describe-stacks')
        [[ $* == '--stack-name openapi-schemas --query Stacks[0].Outputs --output json' ]]
        printf '%s\n' '[{"OutputKey":"SchemaBucketName","OutputValue":"fixture-bucket"},{"OutputKey":"DistributionId","OutputValue":"fixture-distribution"}]'
        ;;
    's3api put-object')
        [[ $1 == --bucket && $2 == fixture-bucket && $3 == --key && $5 == --body ]]
        key=$4 body=$6
        shift 6
        case "$key" in
            schemas/1.0.0/openapi.yaml)
                condition=$1 condition_value=$2
                shift 2
                [[ $* == '--content-type application/yaml --cache-control public, max-age=31536000, immutable' ]]
                case "$condition" in
                    --if-none-match)
                        [[ $condition_value == '*' ]]
                        case "${SCENARIO:-}" in
                            retry|conflict|read_failure|force|force_retry|force_race|force_policy_deny)
                                printf 'Error (PreconditionFailed)\n' >&2; exit 254 ;;
                            concurrent) printf 'Error (ConditionalRequestConflict)\n' >&2; exit 254 ;;
                            snapshot_failure) printf 'Error (AccessDenied)\n' >&2; exit 254 ;;
                        esac
                        ;;
                    --if-match)
                        [[ $condition_value == '"fixture-etag"' ]]
                        case "${SCENARIO:-}" in
                            force) ;;
                            force_race) printf 'Error (PreconditionFailed)\n' >&2; exit 254 ;;
                            force_policy_deny)
                                printf 'Error (AccessDenied) when calling the PutObject operation with an explicit deny in a resource-based policy\n' >&2
                                exit 254
                                ;;
                            *) exit 2 ;;
                        esac
                        ;;
                    *) exit 2 ;;
                esac
                cp "$body" "$MOCK_DIR/snapshot"
                ;;
            openapi.yaml)
                [[ $* == '--content-type application/yaml --cache-control public, max-age=0, s-maxage=300, must-revalidate' ]]
                [[ "${SCENARIO:-}" != current_failure ]] || exit 254
                cp "$body" "$MOCK_DIR/current"
                ;;
            *) exit 2 ;;
        esac
        ;;
    's3api get-object')
        [[ $1 == --bucket && $2 == fixture-bucket && $3 == --key && $4 == schemas/1.0.0/openapi.yaml ]]
        [[ $5 == --query && $6 == ETag && $7 == --output && $8 == text ]]
        [[ "${SCENARIO:-}" != read_failure ]] || exit 254
        cp "$MOCK_DIR/snapshot" "$9"
        printf '%s\n' '"fixture-etag"'
        ;;
    'cloudfront create-invalidation')
        paths=/openapi.yaml
        case "${SCENARIO:-}" in
            force|force_retry) paths="$paths /schemas/1.0.0/openapi.yaml" ;;
        esac
        [[ $* == "--distribution-id fixture-distribution --paths $paths --query Invalidation.Id --output text" ]]
        [[ "${SCENARIO:-}" != invalidation_failure ]] || exit 254
        printf 'fixture-invalidation\n'
        ;;
    'cloudfront wait')
        [[ $* == '--distribution-id fixture-distribution --id fixture-invalidation' ]]
        ;;
    *) exit 2 ;;
esac
EOF
chmod +x bin/aws

publisher=./publish-openapi-schemas.sh
"$publisher" --render >preview
"$publisher" --render | cmp -s preview - || fail 'render is not deterministic'
[[ ! -e calls ]] || fail 'render called AWS'
jq -e '
    .components.schemas
    | .SeatReservationSubmission.properties.body."$ref" == "#/components/schemas/SeatReservationBody"
    and .SeatReservationOperation.properties.result."$ref" == "#/components/schemas/SeatReservationResult"
    and .OperationSubmission.discriminator.mapping.SeatReservation == .OperationSubmission.oneOf[0]."$ref"
    and .Operation.discriminator.mapping.SeatReservation == .Operation.oneOf[0]."$ref"
    and ([.SeatReservationSubmission, .SeatReservationOperation] | all(
        (.required | index("name") != null) and .properties.name.const == "SeatReservation"
    ))
    and (keys | all(test("Message|NativeContext") | not))
' preview >/dev/null || fail 'rendered OpenAPI contract'
jq -e --slurpfile seat schemas/seat-reservation.schema.json '
    .components.schemas as $schemas
    | $seat[0]."$defs" | keys | all(. as $name | $schemas | has("SeatReservation" + $name))
' preview >/dev/null || fail 'missing public components'

"$publisher" >output
cmp -s preview snapshot && cmp -s snapshot current || fail 'published document differs from preview'
grep -Fxq '/openapi.yaml' output || fail 'missing current schema path'
grep -Fxq '/schemas/1.0.0/openapi.yaml' output || fail 'missing versioned schema path'
SCENARIO=retry "$publisher" >output
SCENARIO=concurrent "$publisher" >output
cmp -s preview current || fail 'identical retry changed content'

expect_failure() {
    local scenario=$1 error=$2
    shift 2
    : >calls
    if SCENARIO="$scenario" "$publisher" "$@" >output 2>&1; then fail "$scenario succeeded"; fi
    grep -Fq "$error" output || fail "$scenario did not report $error"
    if grep -q '^cloudfront wait ' calls; then fail "$scenario waited for an invalidation"; fi
}

printf 'different document\n' >snapshot
expect_failure conflict 'already exists with different content'
grep -Fq -- '--force-version' output || fail 'version conflict did not mention --force-version'
if grep -Eq 'put-object .*--key openapi.yaml |^cloudfront ' calls; then fail 'conflict touched current'; fi
expect_failure read_failure 'Could not read'
if grep -Eq 'put-object .*--key openapi.yaml |^cloudfront ' calls; then fail 'read failure touched current'; fi
expect_failure snapshot_failure 'Could not publish'
if grep -Eq 'get-object|put-object .*--key openapi.yaml |^cloudfront ' calls; then fail 'snapshot failure continued'; fi
expect_failure force_race 'Could not replace' --force-version
if grep -Eq 'put-object .*--key openapi.yaml |^cloudfront ' calls; then fail 'rejected override touched current'; fi
grep -Fxq 'different document' snapshot || fail 'rejected override changed the snapshot'
expect_failure force_policy_deny 'Deploy the current template-openapi-schemas.yaml' --force-version
if grep -Eq 'put-object .*--key openapi.yaml |^cloudfront ' calls; then fail 'policy denial touched current'; fi
: >calls
SCENARIO=force "$publisher" --force-version >output
cmp -s preview snapshot && cmp -s snapshot current || fail 'override content differs from preview'
grep -q 'put-object .*--if-match ' calls || fail 'override skipped the conditional write'
: >calls
SCENARIO=force_retry "$publisher" --force-version >output
if grep -q 'put-object .*--if-match ' calls; then fail 'identical override retry replaced the snapshot'; fi
expect_failure current_failure 'Could not update'
cmp -s preview snapshot || fail 'current failure did not preserve the version'
if grep -q '^cloudfront ' calls; then fail 'current failure invalidated the cache'; fi
expect_failure invalidation_failure 'Could not invalidate'
cmp -s preview current || fail 'invalidation failure did not preserve the upload'

public_module=schemas/seat-reservation.schema.json
cp "$public_module" original
for reference in '#/$defs/Missing' './other.schema.json#/$defs/Body' '#/components/schemas/Missing'; do
    jq --arg reference "$reference" '."$defs".Body."$ref" = $reference' original >"$public_module"
    : >calls
    if "$publisher" >output 2>&1; then fail "accepted reference $reference"; fi
    grep -q 'Unresolved reference' output || fail 'missing reference diagnostic'
    [[ ! -s calls ]] || fail 'invalid document reached AWS'
done

printf 'Operations schema publishing checks passed.\n'
