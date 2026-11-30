#!/usr/bin/env bash
set -euo pipefail

fail() { printf 'Seat Event backfill: %s\n' "$1" >&2; exit 1; }

table_name=
apply=false
while [ "$#" -gt 0 ]; do
    case "$1" in
        --table-name)
            [ "$#" -ge 2 ] && [ -z "$table_name" ] || fail 'specify one --table-name TABLE'
            table_name="$2"; shift 2 ;;
        --apply) apply=true; shift ;;
        --help|-h)
            printf 'Usage: %s --table-name TABLE [--apply]\n' "${0##*/}"
            printf 'Uses the AWS CLI profile and region. Without --apply, counts rows only.\n'
            exit 0 ;;
        *) fail 'invalid option; use --help' ;;
    esac
done
[[ "$table_name" =~ ^[a-zA-Z0-9_.-]{3,255}$ && "$table_name" != -* ]] ||
    fail 'specify a DynamoDB table name with --table-name'
command -v aws >/dev/null 2>&1 || fail 'missing AWS CLI'
command -v jq >/dev/null 2>&1 || fail 'missing jq'

export AWS_PAGER=''
names='{"#tenant":"tenant","#event_id":"event_id","#ledger":"ledger","#description":"description","#created":"created_at","#start":"sale_starts_at","#end":"sale_ends_at"}'
missing='attribute_not_exists(#description) OR attribute_not_exists(#created) OR attribute_not_exists(#start) OR attribute_not_exists(#end)'
condition='attribute_exists(#tenant) AND attribute_exists(#event_id) AND #ledger = :ledger'
update='SET #description = if_not_exists(#description, :description), #created = if_not_exists(#created, :created), #start = if_not_exists(#start, :start), #end = if_not_exists(#end, :end)'
cursor_args=()
count=0
while :; do
    page="$(aws dynamodb scan --table-name "$table_name" --consistent-read --no-paginate \
        --projection-expression '#tenant, #event_id, #ledger, #description, #created, #start, #end' \
        --expression-attribute-names "$names" --filter-expression "$missing" --output json \
        ${cursor_args[@]+"${cursor_args[@]}"})" || fail "scan failed after processing $count rows"
    rows="$(jq -c '
        def valid_time:
            type == "string" and test("\\A(0|[1-9][0-9]*)\\z") and tonumber <= 9007199254740991;
        if (.Items | type) != "array" then error("missing scan items") else .Items[] end
        | {":ledger": .ledger, ":description": {S: ("Event ID " + .ledger.N)},
            ":created": {N:"1785542400"}, ":start": {N:"1788220800"}, ":end": {N:"1796083200"}} as $values
        | (if has("description") then .description else $values[":description"] end) as $description
        | (if has("created_at") then .created_at else $values[":created"] end) as $created
        | (if has("sale_starts_at") then .sale_starts_at else $values[":start"] end) as $start
        | (if has("sale_ends_at") then .sale_ends_at else $values[":end"] end) as $end
        | if (.tenant.S | type == "string" and utf8bytelength >= 1 and utf8bytelength <= 64)
            and (.event_id.S | type == "string" and
                 test("\\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\\z"))
            and (.ledger.N | type == "string" and test("\\A[1-9][0-9]*\\z") and tonumber <= 4294967295)
            and ($description.S | type == "string" and utf8bytelength >= 1 and utf8bytelength <= 512)
            and ($created.N | valid_time) and ($start.N | valid_time) and ($end.N | valid_time)
            and ($start.N | tonumber) < ($end.N | tonumber)
          then {key:{tenant,event_id}, values:$values}
          else error("invalid Event ledger, identity, description, or timestamps") end
    ' <<< "$page")" || fail "invalid scan data after processing $count rows"
    if [ -n "$rows" ]; then
        while IFS= read -r row; do
            if "$apply"; then
                key="$(jq -c '.key' <<< "$row")"
                values="$(jq -c '.values' <<< "$row")"
                aws dynamodb update-item --table-name "$table_name" --key "$key" \
                    --expression-attribute-names "$names" --expression-attribute-values "$values" \
                    --condition-expression "$condition" --update-expression "$update" \
                    --output json >/dev/null || fail "update failed after processing $count rows; rerun to resume"
            fi
            count=$((count + 1))
        done <<< "$rows"
    fi
    cursor="$(jq -ce '(.LastEvaluatedKey // {}) | objects' <<< "$page")" || fail 'invalid scan cursor'
    [ "$cursor" != '{}' ] || break
    cursor_args=(--exclusive-start-key "$cursor")
done
if "$apply"; then
    printf 'Seat Events updated: %s\n' "$count"
else
    printf 'Seat Events needing backfill: %s\n' "$count"
fi
