# Electrit Seat Reservation API guide

Manage Seat Events owned by the authenticated tenant. A Seat Reservation holds
a quantity of interchangeable seats in one Seat Class. Confirmation applies to
the full hold.

Send API requests to `https://api.electrit.com`. The OpenAPI schema defines the
request and response shapes. [OpenAPI schema](https://api.electrit.com/openapi.yaml)

## Authentication

Send `Authorization: Bearer <PASETO>` on Operation requests. The service derives
the tenant from the verified PASETO subject. Pass credentials through the
client’s credential store and keep them out of prompts, logs, and examples.

For interactive headless sign-in, send an empty `POST /auth/github/device/start`.
Show the user the returned `verification_uri` and `user_code` so they can approve
in their browser. Keep the `device_code` private. After at least the returned
`interval` in seconds, send `POST /auth/github/device/poll` with a JSON object
containing only `device_code`. On `202`, wait at least the interval in the
response before polling again. On `429`, honor `Retry-After` when present and
back off otherwise. Stop on `403`, `410`, or when `expires_in` from the start
response elapses. After `200`, use the returned `access_token` as the Operations
Bearer credential and discard the device code.

When delegating work on one Event, the token holder can use
`POST /auth/paseto/exchange` to issue a shorter-lived PASETO with Processor Grants
for that Event. The grant can allow `get_event`, `check_seats`, and
`reserve_seats`. Keep the token without Processor Grants in the trusted client
for `get_events`, `create_event`, and `confirm_seats`.
[Authentication routes and grant schema](https://api.electrit.com/openapi.yaml)

## Submit an Operation and read its Result

Send `POST /operations` with `Content-Type: application/json`. Use a fresh UUID
in `id` for each new Operation, `SeatReservation` in `name`, and one command in
`body`. Preserve the serialized request so you can recover an uncertain
submission. The example UUIDs are fixtures. Use the Event and reservation IDs
returned by your own requests.

A successful POST returns HTTP `200` with the current Operation view. If its
`state` is `SUBMITTED`, poll `GET /operations/{id}` using the submitted Operation
UUID and the same tenant. Start with a short delay, back off with jitter for
throttling or transient errors, and set an overall deadline. If the deadline
passes, report completion as unresolved and keep the Operation UUID so polling
can resume.

On `COMPLETED`, inspect `result.type`. `SUCCESS` returns the command’s payload.
`FAILURE` returns a code in `result.payload.code`. For example,
`insufficient_seats` means the API could not place the requested hold and
`reservation_expired` means the hold expired before confirmation.

### Find an Event

List your tenant’s Events with `get_events`. It returns up to 100 entries,
possibly fewer at the response size limit, with no continuation token.

```json
{"id":"10000000-0000-4000-8000-000000000001","name":"SeatReservation","body":{"command":"get_events"}}
```

Use `get_event` when you already know the Event ID. It returns the Event state,
Seat Sale Window, hold timeout, and configured class capacities. Choose a
`ready` Event before checking seats or reserving.

```json
{"id":"10000000-0000-4000-8000-000000000002","name":"SeatReservation","body":{"command":"get_event","event_id":"20000000-0000-4000-8000-000000000001"}}
```

### Check availability and reserve

`check_seats` returns the observed `total` and `available` quantities for every
class. Availability can change before you reserve.

```json
{"id":"10000000-0000-4000-8000-000000000003","name":"SeatReservation","body":{"command":"check_seats","event_id":"20000000-0000-4000-8000-000000000001"}}
```

Submit `reserve_seats` for the Event, class, and quantity the caller authorized.
Reservation requests close one hold timeout before the Seat Sale Window ends. On
`SUCCESS`, save the returned `reservation_id`. The timeout starts when the hold
is created. Delayed Results can refer to an expired hold, and the Result contains
no expiry timestamp.

```json
{"id":"10000000-0000-4000-8000-000000000004","name":"SeatReservation","body":{"command":"reserve_seats","event_id":"20000000-0000-4000-8000-000000000001","class":"general","quantity":2}}
```

### Confirm a hold

When the caller authorizes confirmation, submit `confirm_seats` before the Seat
Sale Window ends. Use the Event ID and the `reservation_id` returned by
`reserve_seats`. The confirmation has its own Operation UUID. After `COMPLETED`
with `SUCCESS`, report the reservation as confirmed and return the
`confirmation_id` if needed.

```json
{"id":"10000000-0000-4000-8000-000000000005","name":"SeatReservation","body":{"command":"confirm_seats","event_id":"20000000-0000-4000-8000-000000000001","reservation_id":"30000000-0000-4000-8000-000000000001"}}
```

### Create an Event

Use `create_event` with class capacities, a hold timeout in seconds, a description,
and sale start and end as integer UTC Unix seconds. The Operation UUID becomes
the Event ID. Completion with `SUCCESS` means the Event is ready.

```json
{"id":"20000000-0000-4000-8000-000000000001","name":"SeatReservation","body":{"command":"create_event","classes":{"general":100,"premium":25},"timeout_seconds":300,"description":"Matinee","sale_starts_at":1893456000,"sale_ends_at":1893542400}}
```

## Recover an uncertain submission

If a POST times out, returns `503`, or loses its response, query the original
Operation UUID first. Use any terminal Result you find. If you get `SUBMITTED`,
allow time for processing and poll with backoff.

Operations have a 24-hour retention period from their last update. Within that
window, if the query returns `404` or the Operation stays `SUBMITTED` after an
uncertain POST, retry only as needed with the same UUID, tenant, name, and
original Body, preserving object key order. A matching retry can republish
work. While the original Operation is retained, `reserve_seats` reuses its
pending transfer ID. An existing hold keeps its original quantity and expiry.

If the retention window has passed or you cannot tell whether it has, stop
automatic retries and investigate the original outcome. After deletion, a POST
with the same UUID can create a new Operation with a different pending transfer
ID and place another hold.

An HTTP `409` means the UUID conflicts with earlier work. Stop and check the
original request before submitting again. After `429`, honor `Retry-After` when
present and back off with jitter otherwise. Renew rejected or expired
credentials for the same tenant before continuing.
