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

dashboard="$(resource OperationsDashboard)"
grep -Fq "DashboardName: !Sub '\${AWS::StackName}-operations-\${AWS::Region}'" <<<"$dashboard"
grep -Fq 'CounterTableName: !If [OwnLedgerCounterTable, !Ref LedgerCounterTable, !Ref ExistingLedgerCounterTableName]' <<<"$dashboard"
grep -Fq -- '- WireGuardGatewayEnabled' <<<"$dashboard"

body="$(awk '/^        - \|$/ { body = 1; next } /^        - CounterTableName:/ { exit } body' <<<"$dashboard")"
gateway="$(awk '/^            - !Sub \|$/ { widget = 1; next } /^            - / && widget { exit } widget' <<<"$dashboard")"

check_body() {
    jq -en --arg body "$body" --arg counter "$1" --arg gateway "$2" '
        ($body | sub("\\$\\{GatewayWidget\\}"; $gateway)
               | gsub("\\$\\{CounterTableName\\}"; $counter) | fromjson) as $dashboard
        | [$dashboard.widgets[] | select(.type == "metric") | .properties.metrics[]] as $metrics
        | ["IntakeFunction", "QueryFunction", "AuthenticationFunction", "TigerBeetleProcessor",
           "TigerBeetleCompletionProcessor", "SeatReservationProcessor",
           "SeatReservationCompletionProcessor"] as $functions
        | ["TigerBeetleQueue", "CompletionQueue", "SeatReservationQueue",
           "SeatReservationCompletionQueue"] as $queues
        | ["TigerBeetleProcessorQueueMapping", "TigerBeetleCompletionProcessorQueueMapping",
           "SeatReservationProcessorQueueMapping", "SeatReservationCompletionProcessorQueueMapping"] as $mappings
        | ["intake", "query", "authentication", "tigerbeetle_executor", "tigerbeetle_completion",
           "seat_submission", "seat_completion"] as $components
        | "AwsLambdaZigDemo/Operations" as $operations
        | "AwsLambdaZigDemo/SeatReservation" as $seat
        | $dashboard.start == "-PT1H" and $dashboard.periodOverride == "inherit"
          and all($dashboard.widgets[]; (.x + .width) <= 24)
          and all($dashboard.widgets[] | select(.type == "metric"); .properties.period == 60)
          and all($dashboard.widgets[]; .type == "text" or .type == "metric")
          and all(["Invocations", "Errors", "Throttles", "Duration"][];
              . as $name
              | ([$metrics[] | select(.[0] == "AWS/Lambda" and .[1] == $name) | .[3]]
                  == ($functions | map("${" + . + "}"))))
          and all(["ApproximateAgeOfOldestMessage", "ApproximateNumberOfMessagesVisible"][];
              . as $name
              | ([$metrics[] | select(.[0] == "AWS/SQS" and .[1] == $name) | .[3]]
                  == ($queues | map("${" + . + ".QueueName}"))))
          and ([$metrics[] | select(.[0] == "AWS/Lambda" and .[1] == "FailedInvokeEventCount") | .[3]]
              == ($mappings | map("${" + . + "}")))
          and ([$metrics[] | select(.[0] == $operations) | .[5]] | unique) == ($components | unique)
          and all($metrics[] | select(.[0] == $operations);
              .[2:5] == ["StackName", "${AWS::StackName}", "Component"])
          and all(["HttpResponses", "QueuePublishes", "IntakeFaults", "CacheLookups",
                   "DeadlineExceeded", "Records", "NativeExecutionMs", "NativeStageRetries"][];
              . as $name | any($metrics[]; .[0] == $operations and .[1] == $name))
          and ([$metrics[] | select(.[0] == $seat) | .[1]] | unique)
              == ["Finalized", "LatencyUnavailable", "QueuePublishes",
                  "QueueToResultMs", "SeatsInFinalizedReservations"]
          and any($metrics[]; .[0] == "AWS/DynamoDB" and .[2] == "TableName" and .[3] == $counter)
          and any($metrics[]; .[0] == "AWS/DynamoDB" and .[3] == "${PendingSignInTable}")
          and ([$metrics[] | select(.[0] == "AWS/EC2")] | length == (if $gateway == "" then 0 else 2 end))
    ' >/dev/null
}

for counter in owned-counter external-counter; do
    check_body "$counter" ''
    check_body "$counter" "$gateway"
done

for mapping in TigerBeetleProcessorQueueMapping TigerBeetleCompletionProcessorQueueMapping \
    SeatReservationProcessorQueueMapping SeatReservationCompletionProcessorQueueMapping; do
    grep -Fq 'Metrics: [EventCount]' <<<"$(resource "$mapping")"
done

for function in IntakeFunction QueryFunction AuthenticationFunction TigerBeetleProcessor \
    TigerBeetleCompletionProcessor SeatReservationProcessor SeatReservationCompletionProcessor; do
    grep -Fq 'METRICS_STACK_NAME: !Ref AWS::StackName' <<<"$(resource "$function")"
done
grep -Fq 'ORIGIN_TIMESTAMP_ATTRIBUTE: seat_origin_sent_ms' <<<"$(resource TigerBeetleProcessor)"
grep -Fq 'Value: !Ref OperationsDashboard' <<<"$(resource OperationsDashboardName)"

for signal in Submit429 Poll429 Submit5xx Poll5xx; do
    filter="$(resource "OperationsDashboardApi$signal")"
    grep -Fq 'LogGroupName: !Ref OperationsApiAccessLogGroup' <<<"$filter"
    grep -Fq "MetricName: $signal" <<<"$filter"
    grep -Fq "MetricNamespace: !Sub AwsLambdaZigDemo/OperationsApi/\${AWS::StackName}" <<<"$filter"
done
printf 'Operations dashboard checks passed.\n'
