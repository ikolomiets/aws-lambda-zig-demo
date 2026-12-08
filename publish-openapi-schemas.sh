#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'publish-openapi-schemas: %s\n' "$1" >&2
    exit 1
}

usage() {
    printf '%s\n' 'Usage: ./publish-openapi-schemas.sh [--render | --force-version]' \
        'Publish the Operations API schema, discovery catalog, and agent documentation using the openapi-schemas stack.' \
        'Use --render to validate references and write the bundled schema to stdout without AWS.' \
        'Use --force-version to replace the published snapshot for info.version.' \
        'Select the AWS CLI profile as usual. The Region defaults to ca-central-1.'
}

case "${1:-}" in
    '') [ "$#" -eq 0 ] || exit 2 ;;
    --render|--force-version) [ "$#" -eq 1 ] || exit 2 ;;
    -h|--help) [ "$#" -eq 1 ] || exit 2; usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null || fail 'jq is required.'
repository_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
schema_dir="$repository_dir/schemas"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/openapi-schemas.XXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT
document="$work_dir/openapi.yaml"

# JSON syntax is valid YAML 1.2. Sort keys so identical sources render identically.
jq -nSe \
    --slurpfile operations "$schema_dir/operations.openapi.json" \
    --slurpfile seat "$schema_dir/seat-reservation.schema.json" '
    def seat_pointer: "#/components/schemas/SeatReservation";
    def embed_refs($prefix):
        walk(if type == "object" and has("$ref") then
            ."$ref" |= if startswith($prefix) then seat_pointer + ltrimstr($prefix) else . end
        else . end);
    def resolves_in($document):
        if type == "string" and test("^#/components/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$") then
            (ltrimstr("#/") | split("/")) as $path | $document | getpath($path) != null
        else false end;
    if ($operations | length) != 1 or ($seat | length) != 1 then
        error("Each public source must contain one document")
    else . end
    | ($seat[0]."$defs"
        | if (.Body == null or .Result == null) then error("Missing public Body or Result") else . end
        | with_entries(.key |= "SeatReservation" + .)
        | embed_refs("#/$defs/")) as $schemas
    | ($operations[0] | embed_refs("./seat-reservation.schema.json#/$defs/"))
    | if any($schemas | keys[]; . as $name | $operations[0].components.schemas | has($name)) then
        error("Public Seat Reservation component name already exists")
    else .components.schemas += $schemas end
    | . as $document
    | if any(.. | objects; has("$id") or has("$dynamicRef")) then
        error("Bundled components must use document-local references")
    else . end
    | [.. | objects | (select(has("$ref")) | ."$ref"), (.discriminator.mapping // {} | .[])] as $references
    | reduce $references[] as $ref (.;
        if $ref | resolves_in($document) then . else error("Unresolved reference: " + ($ref | tojson)) end)
' >"$document" || fail 'Could not bundle the public schemas.'

version="$(jq -er '.info.version | select(test("^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$"))' "$document")" ||
    fail 'info.version must be a stable MAJOR.MINOR.PATCH release.'

if [[ ${1:-} == --render ]]; then
    cat "$document"
    exit 0
fi

command -v aws >/dev/null || fail 'AWS CLI is required.'
export AWS_PAGER= AWS_CLI_AUTO_PROMPT=off
region="${AWS_REGION:-${AWS_DEFAULT_REGION:-ca-central-1}}"
outputs="$(aws cloudformation describe-stacks --region "$region" --stack-name openapi-schemas \
    --query 'Stacks[0].Outputs' --output json)" || fail 'Could not read the openapi-schemas stack.'
bucket="$(jq -er '.[] | select(.OutputKey == "SchemaBucketName") | .OutputValue | strings | select(length > 0)' <<<"$outputs")" ||
    fail 'The hosting stack has no SchemaBucketName output.'
distribution="$(jq -er '.[] | select(.OutputKey == "DistributionId") | .OutputValue | strings | select(length > 0)' <<<"$outputs")" ||
    fail 'The hosting stack has no DistributionId output.'

current_key=openapi.yaml
version_key="schemas/$version/openapi.yaml"
catalog_key=.well-known/api-catalog
guide_key=docs/seat-reservations.md
index_key=llms.txt
current_cache_control='public, max-age=0, s-maxage=300, must-revalidate'
put_snapshot() {
    aws s3api put-object --region "$region" --bucket "$bucket" --key "$version_key" \
        --body "$document" "$@" --content-type application/yaml \
        --cache-control 'public, max-age=31536000, immutable' >/dev/null
}

if ! put_snapshot --if-none-match '*' 2>"$work_dir/put-error"; then
    if ! grep -Eq '\((PreconditionFailed|ConditionalRequestConflict)\)' "$work_dir/put-error"; then
        cat "$work_dir/put-error" >&2
        fail "Could not publish '$version_key'."
    fi
    etag="$(aws s3api get-object --region "$region" --bucket "$bucket" --key "$version_key" \
        --query ETag --output text "$work_dir/existing")" ||
        fail "Could not read '$version_key' after the conditional write failed."
    if ! cmp -s "$document" "$work_dir/existing"; then
        [[ ${1:-} == --force-version ]] ||
            fail "Version '$version' already exists with different content. Choose a new version or rerun with --force-version to replace it."
        [[ -n "$etag" && "$etag" != None && "$etag" != '*' ]] || fail "Missing ETag for '$version_key'."
        if ! put_snapshot --if-match "$etag" 2>"$work_dir/put-error"; then
            cat "$work_dir/put-error" >&2
            if grep -Eq '\(AccessDenied\).*explicit deny in a resource-based policy' "$work_dir/put-error"; then
                fail "Could not replace '$version_key'. Deploy the current template-openapi-schemas.yaml if the openapi-schemas stack still requires If-None-Match."
            fi
            fail "Could not replace '$version_key'."
        fi
    fi
fi

put_current() {
    local key=$1 body=$2 content_type=$3
    aws s3api put-object --region "$region" --bucket "$bucket" --key "$key" \
        --body "$body" --content-type "$content_type" \
        --cache-control "$current_cache_control" >/dev/null ||
        fail "Could not update /$key. Rerun the publisher with the same schema version."
}

put_current "$current_key" "$document" application/yaml
put_current "$catalog_key" "$schema_dir/api-catalog.json" \
    'application/linkset+json; profile="https://www.rfc-editor.org/info/rfc9727"'
put_current "$guide_key" "$repository_dir/$guide_key" 'text/markdown; charset=utf-8'
put_current "$index_key" "$repository_dir/docs/$index_key" 'text/plain; charset=utf-8'
invalidation_paths=("/$current_key" "/$catalog_key" "/$guide_key" "/$index_key")
if [[ ${1:-} == --force-version ]]; then
    invalidation_paths+=("/$version_key")
fi
invalidation="$(aws cloudfront create-invalidation --region "$region" --distribution-id "$distribution" \
    --paths "${invalidation_paths[@]}" --query 'Invalidation.Id' --output text)" ||
    fail 'Could not invalidate the published paths.'
[[ -n "$invalidation" && "$invalidation" != None ]] || fail 'CloudFront returned no invalidation ID.'
aws cloudfront wait invalidation-completed --region "$region" --distribution-id "$distribution" \
    --id "$invalidation" || fail 'CloudFront did not finish invalidating the published paths.'
printf 'Published Operations API schema %s\n' "$version"
printf '/%s\n' "$current_key" "$version_key" "$catalog_key" "$guide_key" "$index_key"
