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
        | ["TigerBeetleQueue", "TigerBeetleAccountLookupQueue", "TigerBeetleCompletionQueue", "SeatReservationQueue",
           "SeatReservationCompletionQueue"] as $queues
        | ["TigerBeetleProcessorQueueMapping", "TigerBeetleAccountLookupQueueMapping", "TigerBeetleCompletionProcessorQueueMapping",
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
          and ([$dashboard.widgets[] | select(.y == 44) | [.x, .width, .height]] | sort)
              == (if $gateway == "" then [[8, 8, 6], [16, 8, 6]]
                  else [[0, 8, 6], [8, 8, 6], [16, 8, 6]] end)
          and any($dashboard.widgets[] | select(.y == 44 and .x == 8);
              .properties.yAxis.left.min == 0 and .properties.yAxis.left.max == 10
              and ([.properties.metrics[] | [.[0:6], .[6].stat]] | sort)
                  == ([("Average", "Maximum") as $stat |
                       [[$operations, "SqsBatchMessages", "StackName", "${AWS::StackName}",
                         "Component", "tigerbeetle_executor"], $stat]] | sort))
          and any($dashboard.widgets[] | select(.y == 44 and .x == 16);
              ([.properties.metrics[] | [.[0:8], .[8].stat]] | sort)
              == (["create_accounts", "create_transfers", "lookup_accounts"] |
                  [.[] as $family | ("Average", "Maximum") as $stat |
                   [[$operations, "NativeBatchEvents", "StackName", "${AWS::StackName}",
                     "Component", "tigerbeetle_executor", "CommandFamily", $family], $stat]] | sort))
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

dlq="$(resource DeadLetterQueue)"
grep -Fxq '    Type: AWS::SQS::Queue' <<<"$dlq"
grep -Fxq '    DeletionPolicy: Delete' <<<"$dlq"
grep -Fxq '      VisibilityTimeout: 20' <<<"$dlq"
grep -Fxq '      MessageRetentionPeriod: 86400' <<<"$dlq"
if grep -Eq 'FifoQueue:|RedrivePolicy:' <<<"$dlq" ||
    grep -Fq 'EventSourceArn: !GetAtt DeadLetterQueue.Arn' "$template"; then
    printf 'Unexpected DLQ type, redrive policy, or consumer.\n' >&2
    exit 1
fi

batching_windows="$(resource SqsBatchingWindowBySize)"
for configured_size in {1..20}; do
    batching_window=0
    if (( configured_size > 10 )); then
        batching_window=1
    fi
    grep -Fxq "    \"$configured_size\": { Seconds: \"$batching_window\" }" <<<"$batching_windows"
done

for processor in TigerBeetleProcessor TigerBeetleCompletionProcessor \
    SeatReservationProcessor SeatReservationCompletionProcessor; do
    batch_size=10
    batch_size_min=1
    case "$processor" in
        TigerBeetleProcessor)
            batch_size=20
            batch_size_min=10
            ;;
        TigerBeetleCompletionProcessor)
            batch_size=1
            ;;
    esac

    queue="${processor%Processor}Queue"
    source="$(resource "$queue")"
    grep -Fxq '    Type: AWS::SQS::Queue' <<<"$source"
    grep -Fxq '      VisibilityTimeout: 20' <<<"$source"
    grep -Fxq '      MessageRetentionPeriod: 345600' <<<"$source"
    redrive="$(awk '/^      RedrivePolicy:$/ { found = 1; next } found && !/^        / { exit } found { print }' <<<"$source")"
    grep -Fxq '        deadLetterTargetArn: !GetAtt DeadLetterQueue.Arn' <<<"$redrive"
    grep -Fxq '        maxReceiveCount: 3' <<<"$redrive"

    mapping="$(resource "${processor}QueueMapping")"
    parameter="${processor}BatchSize"
    batch_config="$(resource "$parameter")"
    grep -Fxq '    Type: Number' <<<"$batch_config"
    grep -Fxq "    Default: $batch_size" <<<"$batch_config"
    grep -Fxq "    MinValue: $batch_size_min" <<<"$batch_config"
    grep -Fxq '    MaxValue: 20' <<<"$batch_config"
    grep -Fxq "      FunctionName: !Ref $processor" <<<"$mapping"
    grep -Fxq "      EventSourceArn: !GetAtt $queue.Arn" <<<"$mapping"
    grep -Fxq '        Metrics: [EventCount]' <<<"$mapping"
    grep -Fxq "      BatchSize: !Ref $parameter" <<<"$mapping"
    grep -Fxq "          SQS_BATCH_SIZE: !Ref $parameter" <<<"$(resource "$processor")"
    grep -Fxq "      MaximumBatchingWindowInSeconds: !FindInMap [SqsBatchingWindowBySize, !Ref $parameter, Seconds]" <<<"$mapping"
    grep -Exq '      FunctionResponseTypes: \[ReportBatchItemFailures\]|        - ReportBatchItemFailures' <<<"$mapping"
done

lookup_queue="$(resource TigerBeetleAccountLookupQueue)"
grep -Fxq '    Type: AWS::SQS::Queue' <<<"$lookup_queue"
if grep -Eq '^      (QueueName|FifoQueue):' <<<"$lookup_queue"; then
    printf 'The lookup queue must be standard and use a generated name.\n' >&2
    exit 1
fi
grep -Fxq '      VisibilityTimeout: 20' <<<"$lookup_queue"
grep -Fxq '      MessageRetentionPeriod: 345600' <<<"$lookup_queue"
grep -Fxq '        deadLetterTargetArn: !GetAtt DeadLetterQueue.Arn' <<<"$lookup_queue"
grep -Fxq '        maxReceiveCount: 3' <<<"$lookup_queue"

lookup_mapping="$(resource TigerBeetleAccountLookupQueueMapping)"
grep -Fxq '    Type: AWS::Lambda::EventSourceMapping' <<<"$lookup_mapping"
grep -Fxq '      FunctionName: !Ref TigerBeetleProcessor' <<<"$lookup_mapping"
grep -Fxq '      EventSourceArn: !GetAtt TigerBeetleAccountLookupQueue.Arn' <<<"$lookup_mapping"
grep -Fxq '      Enabled: true' <<<"$lookup_mapping"
grep -Fxq '      BatchSize: 10' <<<"$lookup_mapping"
grep -Fxq '      MaximumBatchingWindowInSeconds: 0' <<<"$lookup_mapping"
grep -Fxq '        MaximumConcurrency: 2' <<<"$lookup_mapping"
grep -Fxq '        Metrics: [EventCount]' <<<"$lookup_mapping"
grep -Exq '      FunctionResponseTypes: \[ReportBatchItemFailures\]|        - ReportBatchItemFailures' <<<"$lookup_mapping"
grep -Fxq '        MaximumConcurrency: 2' <<<"$(resource TigerBeetleProcessorQueueMapping)"

polling_policy="$(awk '/PolicyName: TigerBeetleProcessorTigerBeetleQueuePoller$/ { found = 1; next }
    found && /^        - / { exit } found { print }' <<<"$(resource TigerBeetleProcessorRole)")"
grep -Fxq '                  - sqs:ReceiveMessage' <<<"$polling_policy"
grep -Fxq '                  - !GetAtt TigerBeetleQueue.Arn' <<<"$polling_policy"
grep -Fxq '                  - !GetAtt TigerBeetleAccountLookupQueue.Arn' <<<"$polling_policy"

seat_submission="$(resource SeatReservationProcessor)"
publish_policy="$(awk '/Action: \[sqs:SendMessage\]$/ { found = 1; next }
    found && !/^              / { exit } found { print }' <<<"$seat_submission")"
grep -Fxq '                - !GetAtt TigerBeetleQueue.Arn' <<<"$publish_policy"
grep -Fxq '                - !GetAtt TigerBeetleAccountLookupQueue.Arn' <<<"$publish_policy"
grep -Fxq '                - !GetAtt SeatReservationCompletionQueue.Arn' <<<"$publish_policy"
grep -Fxq '          TigerBeetleAccountLookupQueue: !Ref TigerBeetleAccountLookupQueue' <<<"$seat_submission"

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
