# Give Seat Availability checks a dedicated TigerBeetle queue

Eventgoers use Seat Availability to decide whether to reserve. Sharing the general
execution queue couples those checks to its batching window and backlog. A dedicated
`TigerBeetleAccountLookupQueue` with a zero-second batching window lets Lambda poll
and schedule checks independently.

Seat Submission chooses the queue after admission because it knows the meaning of
each seat command. It sends admitted `check_seats` requests as lookup-only Processor
Bodies to `TigerBeetleAccountLookupQueue`. It sends native work for `create_event`,
`reserve_seats`, and `confirm_seats` to `TigerBeetleQueue`, which also receives direct
TigerBeetle Operations from Intake. Both native routes carry the seat command in
Context and specify `SeatReservationCompletionQueue` as the Result Queue under the
[Processor Message contract](0003-minimal-processor-messages.md). Seat Submission
sends local Event reads and rejections directly to Seat Completion.

Both mappings invoke one TigerBeetle processor to share native execution and retry
behavior. The lookup mapping can deliver ten records, which sets the minimum for
the processor's shared invocation limit. The extra queue and mapping add resources
to monitor, and both mappings can invoke the processor concurrently against the
same cluster. Seat Availability describes balances when they are read. The native
reservation transfer determines whether seats can be held when the Eventgoer reserves.
See the [availability workflow](../SEAT_RESERVATION.md#availability-workflow) and
[SQS settings](../DEPLOY_AWS_LAMBDA_WITH_SAM.md#sqs-queue-settings-and-retention).
