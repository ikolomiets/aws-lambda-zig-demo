#!/usr/bin/env bash
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
template="$repository_root/template.yaml"

resource() {
    awk -v key="  $1:" '
        found && /^([A-Z]|  [A-Z])/ { exit }
        $0 == key { found = 1 }
        found { print }
    ' "$template"
}

dashboard="$(resource SeatReservationDashboard)"
grep -Fq "DashboardName: !Sub '\${AWS::StackName}-seat-reservations-\${AWS::Region}'" <<<"$dashboard"
grep -Fq 'CounterTableName: !If [OwnLedgerCounterTable, !Ref LedgerCounterTable, !Ref ExistingLedgerCounterTableName]' <<<"$dashboard"
grep -Fq -- '- WireGuardGatewayEnabled' <<<"$dashboard"

body="$(awk '/^        - \|$/ { body = 1; next } /^        - CounterTableName:/ { exit } body' <<<"$dashboard")"
gateway="$(awk '/^            - !Sub \|$/ { widget = 1; next } /^            - / && widget { exit } widget' <<<"$dashboard")"

check_body() {
    jq -en --arg body "$body" --arg counter "$1" --arg gateway "$2" '
        ($body | sub("\\$\\{GatewayWidget\\}"; $gateway)
               | gsub("\\$\\{CounterTableName\\}"; $counter) | fromjson) as $dashboard
        | [$dashboard.widgets[] | select(.type == "metric") | .properties.metrics[]] as $metrics
        | $dashboard.start == "-PT1H" and $dashboard.periodOverride == "inherit"
          and all($dashboard.widgets[]; (.x + .width) <= 24)
          and all($dashboard.widgets[] | select(.type == "metric"); .properties.period == 60)
          and ([$dashboard.widgets[] | select(.type == "metric" and .y < 14)] | length == 6)
          and all($dashboard.widgets[]; .type == "text" or .type == "metric")
          and ([ $metrics[] | select(.[0] == "AWS/SQS" and .[1] == "ApproximateAgeOfOldestMessage") | .[3] ] == [
              "${SeatReservationQueue.QueueName}", "${TigerBeetleQueue.QueueName}", "${SeatReservationCompletionQueue.QueueName}"
          ])
          and ([ $metrics[] | select(.[0] == "AWS/Lambda" and .[1] == "FailedInvokeEventCount") | .[3] ] == [
              "${SeatReservationProcessorQueueMapping}", "${TigerBeetleProcessorQueueMapping}", "${SeatReservationCompletionProcessorQueueMapping}"
          ])
          and any($metrics[]; .[0] == "AWS/DynamoDB" and .[2] == "TableName" and .[3] == $counter)
          and ([$metrics[] | select(.[0] == "AWS/EC2")] | length == (if $gateway == "" then 0 else 2 end))
    ' >/dev/null
}

for counter in owned-counter external-counter; do
    check_body "$counter" ''
    check_body "$counter" "$gateway"
done

for mapping in SeatReservationProcessorQueueMapping TigerBeetleProcessorQueueMapping SeatReservationCompletionProcessorQueueMapping; do
    grep -Fq 'Metrics: [EventCount]' <<<"$(resource "$mapping")"
done

for signal in Submit429 Poll429 Submit5xx Poll5xx; do
    filter="$(resource "SeatDashboardApi$signal")"
    grep -Fq 'LogGroupName: !Ref OperationsApiAccessLogGroup' <<<"$filter"
    grep -Fq "MetricName: $signal" <<<"$filter"
    grep -Fq "MetricNamespace: !Sub AwsLambdaZigDemo/SeatReservationApi/\${AWS::StackName}" <<<"$filter"
done
printf 'Seat Reservation dashboard checks passed.\n'
