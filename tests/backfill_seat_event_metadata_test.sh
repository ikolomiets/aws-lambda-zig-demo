#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
script="$root/scripts/backfill_seat_event_metadata.sh"
export BACKFILL_FIXTURE="$test_dir/items.json" BACKFILL_CALLS="$test_dir/calls"
export PATH="$test_dir:$PATH"

cat >"$test_dir/aws" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == dynamodb && "$3" == --table-name && "$4" == SeatEvents-fixture ]]
action="$2"; shift 4
cursor='' names='' condition='' expression='' key='' values='' filter='' projection=''
consistent=false paginate=true
while [ "$#" -gt 0 ]; do
    case "$1" in
        --consistent-read) consistent=true; shift; continue ;;
        --no-paginate) paginate=false; shift; continue ;;
        --exclusive-start-key) cursor="$2" ;;
        --expression-attribute-names) names="$2" ;;
        --condition-expression) condition="$2" ;;
        --update-expression) expression="$2" ;;
        --key) key="$2" ;;
        --expression-attribute-values) values="$2" ;;
        --filter-expression) filter="$2" ;;
        --projection-expression) projection="$2" ;;
        --output) [ "$2" = json ] ;;
        *) exit 90 ;;
    esac
    shift 2
done
jq -e '."#ledger" == "ledger" and ."#start" == "sale_starts_at" and ."#end" == "sale_ends_at"' \
    >/dev/null <<< "$names"
case "$action" in
    scan)
        "$consistent" && ! "$paginate"
        [[ "$projection" == *'#ledger'* ]]
        for name in description created start end; do
            [[ "$filter" == *"attribute_not_exists(#$name)"* ]]
        done
        printf 'scan %s\n' "${cursor:-first}" >>"$BACKFILL_CALLS"
        jq -c --arg key "${cursor:-null}" '
            def key: {tenant,event_id};
            def missing: has("description") and has("created_at") and has("sale_starts_at") and has("sale_ends_at") | not;
            ($key | fromjson) as $cursor
            | (if $cursor == null then 0 else
                   ([.[] | key] | index($cursor) // error("invalid cursor")) + 1 end) as $index
            | .[$index] as $item
            | {Items: [$item | select(missing)]} +
                (if $index < length - 1 then {LastEvaluatedKey:($item | key)} else {} end)
        ' "$BACKFILL_FIXTURE" ;;
    update-item)
        [[ "$condition" == 'attribute_exists(#tenant) AND attribute_exists(#event_id) AND #ledger = :ledger' ]]
        for name in description created start end; do
            [[ "$expression" == *"#$name = if_not_exists(#$name, :$name)"* ]]
        done
        ledger="$(jq -er '.":ledger".N' <<< "$values")"
        printf 'update %s\n' "$ledger" >>"$BACKFILL_CALLS"
        [ "$ledger" != "${FAIL_LEDGER:-}" ] || exit 1
        jq -e --argjson key "$key" --argjson values "$values" '
            if any(.[]; {tenant,event_id} == $key and .ledger == $values[":ledger"]) then
                map(if {tenant,event_id} == $key then {
                    description:$values[":description"], created_at:$values[":created"],
                    sale_starts_at:$values[":start"], sale_ends_at:$values[":end"]} + . else . end)
            else error("condition failed") end
        ' "$BACKFILL_FIXTURE" >"$BACKFILL_FIXTURE.next"
        mv "$BACKFILL_FIXTURE.next" "$BACKFILL_FIXTURE"
        printf '{}\n' ;;
    *) exit 91 ;;
esac
MOCK
chmod +x "$test_dir/aws"

cat >"$BACKFILL_FIXTURE" <<'JSON'
[
  {"tenant":{"S":"theatre"},"event_id":{"S":"00000000-0000-0000-0000-000000000001"},"ledger":{"N":"1001"}},
  {"tenant":{"S":"theatre"},"event_id":{"S":"00000000-0000-0000-0000-000000000002"},"ledger":{"N":"1002"},
   "description":{"S":"Already migrated"},"created_at":{"N":"2"},"sale_starts_at":{"N":"3"},"sale_ends_at":{"N":"4"}},
  {"tenant":{"S":"cinema"},"event_id":{"S":"00000000-0000-0000-0000-000000000001"},"ledger":{"N":"1003"},
   "description":{"S":"Preserve this"},"sale_ends_at":{"N":"1796083201"}}
]
JSON

"$script" --help >/dev/null
if "$script" --apply >/dev/null 2>&1; then exit 1; fi
[ ! -e "$BACKFILL_CALLS" ]
args=(--table-name SeatEvents-fixture)
[ "$("$script" "${args[@]}")" = 'Seat Events needing backfill: 2' ]
[ "$(grep -c '^scan ' "$BACKFILL_CALLS")" = 3 ]
if grep -q '^update ' "$BACKFILL_CALLS"; then exit 1; fi

if FAIL_LEDGER=1003 "$script" "${args[@]}" --apply >"$test_dir/out" 2>"$test_dir/err"; then exit 1; fi
grep -q 'update failed after processing 1 rows' "$test_dir/err"
[ "$("$script" "${args[@]}")" = 'Seat Events needing backfill: 1' ]
[ "$("$script" "${args[@]}" --apply)" = 'Seat Events updated: 1' ]
[ "$("$script" "${args[@]}")" = 'Seat Events needing backfill: 0' ]
[ "$("$script" "${args[@]}" --apply)" = 'Seat Events updated: 0' ]
[ "$(grep -c '^update ' "$BACKFILL_CALLS")" = 3 ]
jq -e '.[0] | .description.S == "Event ID 1001" and .created_at.N == "1785542400" and
    .sale_starts_at.N == "1788220800" and .sale_ends_at.N == "1796083200"' "$BACKFILL_FIXTURE" >/dev/null
jq -e '.[1] | .description.S == "Already migrated" and .created_at.N == "2"' "$BACKFILL_FIXTURE" >/dev/null
jq -e '.[2] | .description.S == "Preserve this" and .sale_ends_at.N == "1796083201" and
    .sale_starts_at.N == "1788220800" and .created_at.N == "1785542400"' "$BACKFILL_FIXTURE" >/dev/null

jq 'del(.[0].sale_ends_at) | .[0].sale_starts_at.N = "1796083201"' "$BACKFILL_FIXTURE" >"$test_dir/invalid"
mv "$test_dir/invalid" "$BACKFILL_FIXTURE"
if "$script" "${args[@]}" --apply >"$test_dir/out" 2>"$test_dir/err"; then exit 1; fi
grep -q 'invalid scan data' "$test_dir/err"
[ "$(grep -c '^update ' "$BACKFILL_CALLS")" = 3 ]
printf 'PASS: Seat Event backfill regression tests\n'
