---
name: seat-simulator
description: Plan and run this repository's seat-simulator CLI, look up Seat Classes in DynamoDB, size HTTP attempt budgets, and interpret recorded Seat Reservation load runs.
---

# Seat Simulator CLI

Work from the repository root. Use the [simulator guide](../../../docs/LOAD_SIMULATOR.md#run-settings-and-shutdown) and `zig-out/bin/seat-simulator --help` for current options. When a build is needed, use `zig build build-seat-simulator --system zig-pkg` with the [local toolchain and package prerequisites](../../../docs/agents/local-checks.md#host-and-package-prerequisites).

## Look up Seat Classes for a live Event

For live planning with authorized AWS access, read each Seat Event by its owning tenant and Event UUID before choosing class weights. Select the AWS profile, Region, and stack that back the intended Operations API origin. The lookup uses AWS credentials. Build the reader with `zig build build-events --system zig-pkg` if needed. [Seat Event metadata utility](../../../docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#seat-event-metadata-utility)

```sh
./events.sh read --tenant "$EVENT_TENANT" --event-id "$EVENT_ID" |
  jq -e '.classes | map_values(.total)'
```

Use the returned case-sensitive tags for `--class-weight "--literal=$class_tag" "$weight"`, repeating the option for each selected class. An explicit list restricts the candidates to those tags. With no class preference, omit the flags to give all eligible classes equal weight. Report any requested tags missing from the Event or any lookup failure before presenting the plan as verified.

The DynamoDB totals are configured capacity. Live preflight observes current Seat Availability. The metadata lookup is a separate read from the offline `--plan` invocation. [Plan and preflight](../../../docs/LOAD_SIMULATOR.md#plan-and-preflight)

## Plan or run a workload

- Use scripted mode for deterministic fixtures, virtual time, and fault experiments. Add `--plan` to either mode to validate and print normalized settings without network activity or run files. A [live plan](../../../docs/LOAD_SIMULATOR.md#live-plan) still needs the intended HTTPS origin, Event allowlist, and a suitable pre-issued `PASETO_TOKEN` in the environment.
- Keep credentials out of commands, logs, and reports. Run live traffic only when authorized for the specified target and workload. Live preflight sends Operations, and the workload can place holds and allocate seats. Use the [live execution guide](../../../docs/LOAD_SIMULATOR.md#live-execution) for target and credential requirements.
- Size the attempt ceiling from expected Visits, Operations per Visit, POST attempts, and GET polls. A direct-entry Visit can submit Get Event, Check Seats, Reserve, and Confirm Operations. Each Operation can use a POST and several GETs. Use comparable run evidence, account for stages that the earlier run never reached, and allow room for setup, retries, and drain. State any assumptions behind a recommended ceiling.
- `--max-attempts` is shared across all phases and routes. Hitting it stops new dispatch, including drain GETs. `--max-unresolved` starts drain when the unresolved disposition count reaches its threshold. Per-Operation POST and GET allowances, observation timeouts, and route rates constrain different parts of the workload. See [workload limits](../../../docs/LOAD_SIMULATOR.md#workload-profile) and [Operation policy](../../../docs/LOAD_SIMULATOR.md#operation-policy).

### Set the delay before Reserve

`--reserve-delay DELAY` starts after a Visit observes a Check Result and chooses Reserve. It works in scripted and live runs and defaults to `0ns`. Use a fixed duration such as `30s` or an inclusive range such as `25s..35s` to sample a delay with a 30-second mean. The simulator releases the Check's HTTP slot and pending Operation capacity during the wait.

Account for the delay in `--visit-timeout` and the active profile. Before starting Reserve, the simulator rechecks the Visit deadline and the Reserve cutoff, which is the sale end minus the Reservation Time Limit. The hold begins when Reserve creates it. Budget `--confirm-delay` separately against that hold. For 30-second mean delays on both gaps, use `--reserve-delay 25s..35s --confirm-delay 25s..35s`.

### Size the confirmation drain

Use a positive `--drain` by default for workloads that measure confirmations. Each Visit needs to submit its Confirm before drain begins. From the last expected Check Result, allow for the upper end of `--reserve-delay`, Reserve admission and Result observation, the upper end of `--confirm-delay`, and time to dispatch Confirm. Drain polls for Results of Operations that already dispatched.

Estimate the pending Operations at the active cutoff from a comparable run or the planned rate and Result latency. For `N` pending Operations and `K` more GETs each, budget `N × K / drain_get_rate` seconds of route capacity, ignoring burst credit. Also allow time for `K` polling intervals with jitter and HTTP latency, and leave margin for queued attempts and retry backoff. Check that the remaining GET allowances, Operation observation deadlines, and shared `--max-attempts` budget support those polls. State the assumptions when recommending a drain duration. [Workload profile](../../../docs/LOAD_SIMULATOR.md#workload-profile) and [Operation policy](../../../docs/LOAD_SIMULATOR.md#operation-policy)

For example, 40 pending confirmations at 50 GET/s need 2.4 seconds of route capacity for three polls each. With a 1-second poll interval and up to 200 ms of jitter, start with `--drain 15s --drain-get-rate 50` to allow for response and retry delays. A 120-second active profile then allows up to 135 seconds after preflight. If the user sets a fixed total, budget drain within it and explain how the shorter active phase affects late Confirm submissions.

## Analyze a recorded run

- Use the supplied run directory when available. For the latest run, compare the start times in `settings.json` across candidate directories under the checkout or the specified `--output-dir`. Include an incomplete latest run in the findings if its summary is missing.
- Run `scripts/analyze_seat_simulator_log.sh 'run-<id>/run.log'` from the repository root, substituting the actual path. Read the paired settings snapshot and the log's progress and phase totals. The analyzer requires one complete final summary. Its exit status validates the summary, while the run's own status, stop reason, and counters describe the outcome.
- Separate setup traffic from workload averages. For workload attempts per started Visit, divide post-setup POSTs and GETs by the number of Visits started in the same workload. If comparing warm-up with the active period, account for Visits that cross the boundary or use the per-Visit records. Use the final totals when explaining the global cap. Check inventory, phase duration, polling policy, and stop conditions before comparing runs.
- Reconcile unresolved counts with unique records in `recovery.jsonl`. When command-level counts matter, read the command from the decoded original submission and report aggregates. An unresolved Reserve may still have placed a hold. Keep recovery payloads private and treat replay as a separate operation requiring authorization.
- Report the cause of shutdown separately from business and operational outcomes. Check `visit_policy.reserve_delay` and `visit_policy.confirm_delay` in `settings.json` before interpreting low Reserve or Confirm counts. Runs recorded before `--reserve-delay` used a zero delay before Reserve. Use matching server-side evidence for claims about the backend or eventual Operation Results. See [private run files](../../../docs/LOAD_SIMULATOR.md#private-run-files) and [summary semantics](../../../docs/LOAD_SIMULATOR.md#summarizing-a-recorded-run).
