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
schema_version="$(jq -er '.info.version' schemas/operations.openapi.json)"
export MOCK_VERSION_KEY="schemas/$schema_version/openapi.yaml"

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
            "$MOCK_VERSION_KEY")
                condition=$1 condition_value=$2
                shift 2
                [[ $* == '--content-type application/yaml --cache-control public, max-age=31536000, immutable' ]]
                case "$condition" in
                    --if-none-match)
                        [[ $condition_value == '*' ]]
                        case "${SCENARIO:-}" in
                            concurrent) printf 'Error (ConditionalRequestConflict)\n' >&2; exit 254 ;;
                            snapshot_failure) printf 'Error (AccessDenied)\n' >&2; exit 254 ;;
                        esac
                        if [[ -e "$MOCK_DIR/snapshot" ]]; then
                            printf 'Error (PreconditionFailed)\n' >&2
                            exit 254
                        fi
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
            .well-known/api-catalog)
                [[ $# -eq 4 && $1 == --content-type && $3 == --cache-control ]]
                [[ $2 == 'application/linkset+json; profile="https://www.rfc-editor.org/info/rfc9727"' ]]
                [[ $4 == 'public, max-age=0, s-maxage=300, must-revalidate' ]]
                [[ "${SCENARIO:-}" != catalog_failure ]] || exit 254
                cp "$body" "$MOCK_DIR/catalog"
                ;;
            *) exit 2 ;;
        esac
        ;;
    's3api get-object')
        [[ $1 == --bucket && $2 == fixture-bucket && $3 == --key && $4 == "$MOCK_VERSION_KEY" ]]
        [[ $5 == --query && $6 == ETag && $7 == --output && $8 == text ]]
        [[ "${SCENARIO:-}" != read_failure ]] || exit 254
        cp "$MOCK_DIR/snapshot" "$9"
        printf '%s\n' '"fixture-etag"'
        ;;
    'cloudfront create-invalidation')
        paths='/openapi.yaml /.well-known/api-catalog'
        case "${SCENARIO:-}" in
            force|force_retry) paths="$paths /$MOCK_VERSION_KEY" ;;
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
jq -es 'length == 1 and (.[0] | has("openapi") and (has("linkset") | not))' preview >/dev/null ||
    fail 'render must emit only the OpenAPI document'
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

jq -e '
    (has("security") | not)
    and (.paths | map_values(map_values(.security))) == {
        "/operations": {"post": [{"PasetoBearer": []}]},
        "/operations/{id}": {"get": [{"PasetoBearer": []}]},
        "/auth/github/exchange": {"post": [{"GitHubBearer": []}]},
        "/auth/paseto/exchange": {"post": [{"PasetoBearer": []}]},
        "/auth/github/device/start": {"post": []},
        "/auth/github/device/poll": {"post": []},
        "/auth/github/authorize": {"get": []},
        "/auth/github/callback": {"get": [{"GitHubBrowserBinding": []}]},
        "/auth/github/redeem": {"post": []}
    }
    and (.components.securitySchemes | map_values(del(.description))) == {
        "PasetoBearer": {"type": "http", "scheme": "bearer", "bearerFormat": "PASETO v4.public"},
        "GitHubBearer": {"type": "http", "scheme": "bearer", "bearerFormat": "GitHub OAuth App user access token"},
        "GitHubBrowserBinding": {"type": "apiKey", "in": "header", "name": "Cookie"}
    }
' preview >/dev/null || fail 'rendered OpenAPI route security'

jq -e '
    .paths as $paths
    | .components.responses as $responses
    | $paths["/auth/github/device/poll"].post.responses as $poll
    | ([
        $paths["/auth/github/exchange"].post,
        $paths["/auth/paseto/exchange"].post,
        $paths["/auth/github/device/poll"].post,
        $paths["/auth/github/redeem"].post
    ] | all(.responses["200"]."$ref" == "#/components/responses/IssuedPaseto"))
    and ([$paths["/auth/github/authorize"], $paths["/auth/github/callback"]]
        | all(.get.responses["302"]
            | (has("content") | not)
            and (.headers | keys) == ["Cache-Control", "Location", "Referrer-Policy", "Set-Cookie"]))
    and $poll["202"].content["application/json"].schema.properties.error.const == "authorization_pending"
    and $poll["429"].headers["Retry-After"].schema.minimum == 1
    and $poll["410"]."$ref" == "#/components/responses/SignInGone"
    and ([$paths["/auth/github/exchange"].post, $paths["/auth/paseto/exchange"].post]
        | all(.responses["401"]."$ref" == "#/components/responses/AuthenticationUnauthorized"))
    and ([$paths["/operations"].post, $paths["/operations/{id}"].get]
        | all(.responses["401"]."$ref" == "#/components/responses/Unauthorized"))
    and $responses.AuthenticationUnauthorized.headers["WWW-Authenticate"].schema.const == "Bearer"
    and $responses.AuthenticationUnauthorized.content["application/json"].example.error == "unauthorized"
    and $responses.Unauthorized.content["text/plain"].schema.type == "string"
' preview >/dev/null || fail 'rendered OpenAPI authentication responses'

assert_publication_steps() {
    diff -u <(printf '%s\n' "$@") <(sed -En \
        -e 's/^s3api (put|get)-object .* --key ([^ ]+) .*/\1 \2/p' \
        -e 's/^cloudfront (create-invalidation|wait) .*/\1/p' calls) || fail 'unexpected publication sequence'
}

"$publisher" >output
cmp -s preview snapshot && cmp -s snapshot current || fail 'published document differs from preview'
cmp -s schemas/api-catalog.json catalog || fail 'published catalog differs from source'
jq -es '. == [{"linkset": [
    {"anchor": "/.well-known/api-catalog", "item": [{"href": "/operations"}]},
    {"anchor": "/operations", "service-desc": [{"href": "/openapi.yaml", "type": "application/yaml"}]}
]}]' catalog >/dev/null || fail 'published Linkset contract'
assert_publication_steps "put $MOCK_VERSION_KEY" 'put openapi.yaml' 'put .well-known/api-catalog' create-invalidation wait
grep -Fxq '/openapi.yaml' output || fail 'missing current schema path'
grep -Fxq "/$MOCK_VERSION_KEY" output || fail 'missing versioned schema path'
grep -Fxq '/.well-known/api-catalog' output || fail 'missing catalog path'
"$publisher" >output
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
assert_publication_steps "put $MOCK_VERSION_KEY" "get $MOCK_VERSION_KEY" "put $MOCK_VERSION_KEY" \
    'put openapi.yaml' 'put .well-known/api-catalog' create-invalidation wait
: >calls
SCENARIO=force_retry "$publisher" --force-version >output
if grep -q 'put-object .*--if-match ' calls; then fail 'identical override retry replaced the snapshot'; fi
expect_failure current_failure 'Could not update'
cmp -s preview snapshot || fail 'current failure did not preserve the version'
assert_publication_steps "put $MOCK_VERSION_KEY" "get $MOCK_VERSION_KEY" 'put openapi.yaml'
rm -f snapshot current catalog
expect_failure catalog_failure 'Could not update /.well-known/api-catalog'
assert_publication_steps "put $MOCK_VERSION_KEY" 'put openapi.yaml' 'put .well-known/api-catalog'
cmp -s preview snapshot && cmp -s snapshot current || fail 'catalog failure did not preserve the schema uploads'
[[ ! -e catalog ]] || fail 'catalog failure left a catalog object'
: >calls
"$publisher" >output
assert_publication_steps "put $MOCK_VERSION_KEY" "get $MOCK_VERSION_KEY" \
    'put openapi.yaml' 'put .well-known/api-catalog' create-invalidation wait
cmp -s schemas/api-catalog.json catalog || fail 'retry did not publish the catalog'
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
