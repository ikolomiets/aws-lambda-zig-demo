# Deploy the Operations API and processors with SAM

This guide documents how to deploy the Zig Lambda packages in this repository
using AWS SAM and `template.yaml`.

The [Operations API Gateway specification](API_GATEWAY.md) owns the current HTTP
and integration contract. This guide owns deployment values, infrastructure
updates, operational commands, and cleanup.

SAM deploys seven Lambda functions as one CloudFormation-managed stack. It creates
their execution roles, one public HTTP API for intake and query, the DynamoDB
operations table, five SQS source queues and mappings, durable Events, and an owned or
referenced Ledger Counter table. The data flows are:

```text
intake -> TigerBeetleQueue -> tiger-beetle-processor -> TigerBeetleCompletionQueue -> tiger-beetle-completion-processor -> DynamoDB
intake -> SeatReservationQueue -> seat-reservation-processor
  -> TigerBeetleAccountLookupQueue (check_seats) or TigerBeetleQueue (native writes)
  -> tiger-beetle-processor -> SeatReservationCompletionQueue -> seat-reservation-completion-processor -> DynamoDB
```

Seat submission sends local reads and rejections directly to seat completion. Events and
Ledger Counters are retained independently of the Operations TTL.

The Authentication Lambda serves GitHub exchange, managed sign-in, and Processor
Grants exchange on the same API. [GitHub deployment configuration](#direct-github-token-exchange)

The template can also provision an optional EC2 WireGuard gateway that routes
TigerBeetle processor traffic to TigerBeetle on a development workstation. While
the TigerBeetle processor is VPC-attached, SAM supplies outbound IPv6 access to the regional SQS
dual-stack endpoint through a stack-owned egress-only internet gateway (EIGW).
The gateway is disabled by default; enabling it adds EC2 and Elastic IP charges.

## Contents

- [Assumptions](#assumptions) · [SSO authentication](#1-authenticate-with-aws-sso)
- [Build and package](#2-build-and-package-the-zig-lambdas) · [Template validation](#3-validate-the-sam-template)
- [Stack resources](#4-understand-what-the-template-creates) · [Deployment values](#5-preserve-the-intake-function-name-and-choose-deployment-values)
- [Full deployment](#6-deploy-with-sam-guided-mode) · [Development code updates](#development-code-updates) · [Rebuild and redeploy](#12-update-the-deployed-lambda-code)
- [Direct GitHub token exchange](#direct-github-token-exchange)
- [PASETO expiration cutover](#paseto-expiration-cutover)
- [Gateway operation](#7-configure-and-operate-the-wireguard-gateway) · [Gateway diagnostics](#diagnose-failures) · [Key rotation](#rotate-wireguard-keys)
- [API checks](#8-test-query-get-and-intake-post) · [API access logs](#inspect-api-access-logs) · [Lambda logs](#9-download-lambda-logs)
- [Operations dashboard](#monitor-operations)
- [Custom API domain and Cloudflare DNS](#custom-api-domain-and-cloudflare-dns)
- [Publish the Operations API schema](#publish-the-operations-api-schema)
- [Operation persistence utility](#10-create-read-update-and-delete-persisted-operations) · [Seat Event utility](#seat-event-metadata-utility) · [Ledger counter utility](#global-ledger-counter-utility) · [Queue utility](#11-send-receive-and-check-queued-operations)
- [Persistence configuration diagnostics](#troubleshoot-persistence-command-configuration) · [Lambda initialization diagnostics](#troubleshoot-lambda-initialization)
- [Stack deletion](#13-delete-the-sam-stack) · [Security note](#security-note)

## Assumptions

- AWS CLI v2 and SAM CLI are installed.
- `unzip` and `file` are installed for package validation. Zig creates the ZIPs.
- `jq` 1.6 or newer is installed for deployment guards, `lambda_logs.sh`, deployed seat scenarios, and shell regression tests.
- Bash 3.2 or newer and curl are installed when running deployed seat scenarios.
- Git is installed for AWS privacy checks and their regression tests.
  Shell regression tests use Bash and `jq`.
- You have an IAM Identity Center / SSO profile named `dev`.
- The deployment region is `ca-central-1`.
- `template.yaml` exists in this repository.
- The seven archives under `zig-out/packages/` listed in
  [the packaging procedure](#2-build-and-package-the-zig-lambdas) each contain
  one Linux ARM64 executable named `bootstrap`.
- The Operation HTTP API is intentionally public for authenticated demo testing.
- The fixed physical name `TigerBeetleQueue` permits only one such queue per AWS
  account and region; deploy only one stack using this template in that scope.
- `LAMBDA_PRINCIPAL` defaults to `'*'` unless you override the
  `LambdaPrincipal` template parameter.
- `PASETO_PUBLIC_KEY` contains the padded Base64 Ed25519 public key generated
  by `zig-out/bin/paseto keygen`. The corresponding private key remains only
  in the token-signing environment.

Enabling the WireGuard gateway additionally requires:

- An existing VPC with distinct public gateway and Lambda subnets.
- An internet gateway and an active `0.0.0.0/0` route from the gateway public
  subnet to that internet gateway.
- An active IPv6 CIDR association on the VPC and exactly one active IPv6 `/64`
  association on the Lambda subnet contained by that VPC allocation. These
  associations remain externally managed.
- VPC DNS support and DNS hostnames enabled so the AWS SDK can resolve regional
  dual-stack service names.
- The Lambda subnet's effective route table, with no unmanaged `::/0` route and
  no route already claiming `10.200.0.0/24` unless that route is owned by the
  existing deployment of this stack.
- A Lambda-subnet network ACL that permits outbound IPv6 TCP/443 and returning
  inbound TCP/1024-65535. Nontrivial ordered policies require operator review.
- No unmanaged EIGW attached to the VPC. A VPC can have only one EIGW; the stack
  must be able to create and own it for this deployment.
- For the recommended isolated topology, an unused IPv4 `/28` in the VPC and
  permission to create and tag a subnet, route table, and route-table
  association. Assign the IPv6 `/64` outside this template and helper.
- Local WireGuard tools (`wg` and the platform-specific interface helper) on a
  workstation that can initiate outbound UDP/51820 to the gateway Elastic IP.
- `wg` must be on `PATH` for `wireguard-gateway-setup.sh` to generate the default gateway pair
  when both default SSM parameters are absent.
- Permission for the deployment identity to create, inspect, and delete the
  additional EC2 instance, Elastic IP, security groups, IPv4 and IPv6 routes,
  EIGW, IAM role and instance profile, launch template, and TigerBeetle processor
  network interfaces. Preflight also describes VPCs, subnets, route tables,
  EIGWs, network ACLs, VPC DNS attributes, Lambda versions, and network
  interfaces, and probes regional SQS dual-stack availability with
  `sqs:ListQueues`.
- `ssm:GetParameter` and `ssm:PutParameter` on
  `/applications/${STACK_NAME}/wireguard/gateway-private-key` and
  `/applications/${STACK_NAME}/wireguard/gateway-public-key`, plus
  `ssm:DeleteParameter` on
  the private path for rollback if paired creation fails.

## 1. Authenticate with AWS SSO

For direct `aws` and `sam` commands, authenticate the local AWS CLI profile
with IAM Identity Center.

```sh
aws sso login --profile dev
```

Optionally inspect the account and assumed role selected by the profile. This is
an identity check, not a token-validity step.

```sh
aws sts get-caller-identity --profile dev
```

Expected ARN shape:

```text
arn:aws:sts::<account-id>:assumed-role/AWSReservedSSO_.../<user>
```

Deployments, cleanup, and full dry runs that need stack ARN discovery require an
SSO-backed profile. The helper clears inherited static credential variables,
exports the selected profile, and runs `aws sso login --profile <profile>`
before AWS inspection. A login failure stops the run. Full dry runs with both
ARNs supplied and development dry runs work offline.

## 2. Build and package the Zig Lambdas

Use Zig 0.17.x (minimum 0.17.0). Check `zig version` reports a `0.17.*` version
before building. The TigerBeetle processor executable requires a compatible
patched standard library at `../zig/lib` through its `build.zig` override.
The validated compiler and patched library pair is 0.17.1. Keep that sibling
checkout available for builds and packaging. The other six Lambda functions
and the host tools use the compiler's bundled library.
The build resolves the Zig 0.17-compatible Lambda runtime pinned in
[`build.zig.zon`](../build.zig.zon). The
[hostname scheduling reproducer](ZIG_0_16_HOSTNAME_CONNECT_STALL.md#standalone-deterministic-reproducer)
documents the low-worker scheduling defect, the patch, and current checks.

The processor uses the official TigerBeetle 0.18.2 client. Upgrade the replica to 0.18.2 or a
compatible newer release before deploying this client. For a future client upgrade, update the
release URL and Zig content hash in the manifest and the archive directory in `build.zig`, then
rerun the native and cross-build checks. [TigerBeetle 0.18.2 compatibility](https://github.com/tigerbeetle/tigerbeetle/releases/tag/0.18.2)

**AWS SDK retry limits.** The upgrade from `5b61c4a8` to `83e5cbbb` applies
`Config.max_attempts` to the shared HTTP client. For Seat Submission and Seat
Completion, this reduces the effective limit for DynamoDB and SQS calls from
three attempts to one, including the initial request. A transient failure on
the initial `create_event` read can now require SQS redelivery because the SDK
no longer retries that read. After an uncertain write, the processor still
issues a separate readback to determine the outcome.

For clients without an explicit attempt limit, the SDK now honors
`AWS_MAX_ATTEMPTS`, then the selected AWS profile's `max_attempts`, with a
default of three total attempts. Check both settings before rollout.

After [provisioning the pinned packages](agents/local-checks.md#host-and-package-prerequisites),
run the repository check gate separately before deployment. It checks Zig
formatting and shell syntax, then runs the offline Zig tests, 19 Lambda and
Pending Sign-in runtime tests, and two PASETO CLI HTTP integration tests:

```sh
./check.sh
```

To run the complete socket-free offline gate, use:

```sh
./check.sh --offline
```

When changing existing shell scripts, select and run the applicable direct Bash
commands from the [shell regression table](agents/local-checks.md#shell-regression-checks).
The deployment-helper tests mock AWS commands, so they require Bash and `jq`,
with no AWS credentials or network access. Shell regression suites execute only
when selected, outside the Zig build graph, `check.sh`, and CI. The Zig `check`
target depends on the offline `test` and loopback `test-runtime` aggregates.

To run only the loopback runtime integration suite, use:

```sh
zig build test-runtime --summary all
```

The suite exercises all seven handlers through a fake Runtime API on `127.0.0.1`
with external effects mocked. It requires loopback socket access, with no AWS
credentials or live TigerBeetle replica. The combined `check` target and default
`./check.sh` gate therefore require loopback access too. Both full and development
deployments, including dry runs, build and validate packages without running the
repository gate. Run `./check.sh` explicitly or rely on the CI gate before deploying.
Ordinary builds and `package` do not run tests automatically.

Build and package the stripped Lambda executables in `safe` mode for AWS Lambda
ARM64. ARM64 is also the project build default; `-Darch=arm` keeps the deployment
command explicit.

```sh
zig build package --release -Darch=arm
```

The build also installs the host-native `paseto` utility and the local command
implementations invoked by `persistence.sh`, `queue.sh`, `events.sh`, and
`ledger-counter.sh`, along with the [offline Seat Reservation simulator](LOAD_SIMULATOR.md#run-settings-and-shutdown).
The Events and Ledger Counter utilities can also be built separately with
`zig build build-events` and `zig build build-ledger-counter`.
Each Lambda zip
contains only its handler's root-level `bootstrap`.

Verify that all seven built artifacts are Linux ARM64 executables.

```sh
file zig-out/bin/intake/bootstrap \
  zig-out/bin/query/bootstrap \
  zig-out/bin/authentication/bootstrap \
  zig-out/bin/tiger_beetle_processor/bootstrap \
  zig-out/bin/tiger_beetle_completion_processor/bootstrap \
  zig-out/bin/seat_reservation_processor/bootstrap \
  zig-out/bin/seat_reservation_completion_processor/bootstrap
```

Before deploying, check that the TigerBeetle processor bootstrap is a stripped ARM64 glibc
executable with the epoll, eventfd, and timerfd markers and no `io_uring` markers.

```sh
tiger_beetle_processor_bootstrap=zig-out/bin/tiger_beetle_processor/bootstrap
file "$tiger_beetle_processor_bootstrap"
strings "$tiger_beetle_processor_bootstrap" | rg 'epoll_create1|eventfd|timerfd_create'
if strings "$tiger_beetle_processor_bootstrap" | rg -i 'io_uring'; then
  echo 'unexpected io_uring marker in TigerBeetle processor bootstrap' >&2
  exit 1
fi
```

The TigerBeetle processor bootstrap is linked against the Amazon Linux 2023 ARM64 glibc loader. On a Linux
machine with binutils installed, inspect the loader and dynamic dependencies explicitly:

```sh
readelf -lW "$tiger_beetle_processor_bootstrap" | rg 'Requesting program interpreter|ld-linux-aarch64'
readelf -dW "$tiger_beetle_processor_bootstrap" | rg 'NEEDED'
```

The same marker checks apply to `assets/lib/aarch64-linux-gnu.2.27/libtb_client.a` in the
[pinned client package](ZIG_WRAPPER_FOR_TIGERBEETLE.md#build-boundary).

Intake, query, native completion, and both seat processors are single-threaded, statically linked
executables:

```text
ELF 64-bit LSB executable, ARM aarch64, statically linked, stripped
```

The authentication bootstrap is statically linked and uses cancellable I/O
tasks to bound sign-in requests before the Lambda deadline.

TigerBeetle processor is multithread-capable because the TigerBeetle C client completes
requests on a native callback thread. It is a stripped ARM64 glibc executable
and `file` reports it as dynamically linked. Amazon Linux 2023 supplies the
glibc loader and libraries; do not expect the TigerBeetle processor bootstrap to be
static.

The explicit `package` target installs the existing executables and writes these
seven archives relative to the Zig installation prefix (`zig-out` by default):

```text
zig-out/packages/intake-lambda.zip
zig-out/packages/query-lambda.zip
zig-out/packages/authentication-lambda.zip
zig-out/packages/tiger-beetle-processor.zip
zig-out/packages/tiger-beetle-completion-processor.zip
zig-out/packages/seat-reservation-processor.zip
zig-out/packages/seat-reservation-completion-processor.zip
```

For each archive, `unzip -Z1 <archive>` must print exactly `bootstrap`.
`deploy.sh` runs the `package` target and validates each archive's presence,
nonempty size, and single root-level entry after inspecting the bootstraps.
Ordinary `zig build` and the offline test suite do not create or refresh ZIPs.

SAM reads these paths from the matching `CodeUri` properties in `template.yaml`.
The previous root-level archives with the same filenames are unused. Their
removal remains manual; neither the build nor the deployment helper deletes them.

### Deferred TigerBeetle processor cold-start acceptance

Local bootstrap inspection proves the architecture, glibc linkage, and native epoll artifact only;
it does not prove Lambda cold-start acceptance. Do not refresh the zip files, deploy, invoke SQS, or
claim cold-start acceptance as part of this artifact-only validation.

After a separately authorized deployment, inspect the published TigerBeetle processor version and its first
invocation in the target environment. Confirm the Lambda ARM64 architecture, the expected
`provided.al2023` runtime, the configured TigerBeetle address, successful native-client
initialization, and a completed accounting operation in CloudWatch logs. Also verify that the
TigerBeetle processor subnet route/security-group path reaches the TigerBeetle replica and that a deferred
invocation after the first cold start reuses the retained client. Record the invocation ID,
bootstrap logs, and operation result before accepting the cold start; a timeout, initialization
error, or SQS retry is not acceptance evidence.

## 3. Validate the SAM template

Run basic SAM validation.

```sh
sam validate \
  --template-file template.yaml \
  --region ca-central-1
```

Run stricter lint validation.

```sh
sam validate --lint \
  --template-file template.yaml \
  --region ca-central-1
```

Both commands should report that `template.yaml` is valid.

## 4. Understand what the template creates

`template.yaml` defines these resources:

- `OperationsTable`: `AWS::DynamoDB::Table`
- `SeatEventsTable`: on-demand table, String partition key `tenant` and sort key `event_id`, without TTL
- `LedgerCounterTable`: conditional owned on-demand table, String partition key `counter_id`, without sort key or TTL
- `SeatReservationQueue` and `SeatReservationCompletionQueue`: standard SQS queues
- `SeatReservationProcessor` and `SeatReservationCompletionProcessor`: Lambda functions with generated execution roles
- `SeatReservationProcessorQueueMapping` and `SeatReservationCompletionProcessorQueueMapping`: SQS event-source mappings
- `TigerBeetleQueue`: `AWS::SQS::Queue`
- `TigerBeetleAccountLookupQueue`: standard SQS queue for admitted `check_seats` requests
- `TigerBeetleCompletionQueue`: `AWS::SQS::Queue`
- `IntakeFunction`: `AWS::Serverless::Function`
- `QueryFunction`: `AWS::Serverless::Function`
- `OperationsApi`: `AWS::Serverless::HttpApi` and its generated `$default` stage
  with catalog and schema routes that import the CloudFront hostname from the
  [schema hosting stack](#publish-the-operations-api-schema)
- `OperationsApiAccessLogGroup`: `AWS::Logs::LogGroup` with seven-day retention,
  deleted on stack deletion or replacement
- `OperationsApiAccessLogPolicy`: stack-owned `AWS::Logs::ResourcePolicy` allowing
  `delivery.logs.amazonaws.com` to create streams and write events only in that
  access-log group, conditioned on the stack's account and Region
- `IntakeApiPermission` and `QueryApiPermission`: `lambda:InvokeFunction` grants
  to `apigateway.amazonaws.com`, restricted to this API's default stage and the
  intended POST or GET route, within the stack's account
- `TigerBeetleProcessor`: `AWS::Serverless::Function`
- `TigerBeetleProcessorRole`: `AWS::IAM::Role`
- `TigerBeetleProcessorQueueMapping`: `AWS::Lambda::EventSourceMapping`
- `TigerBeetleAccountLookupQueueMapping`: `AWS::Lambda::EventSourceMapping` for the same processor
- `TigerBeetleCompletionProcessor`: `AWS::Serverless::Function`
- `TigerBeetleCompletionProcessorRole`: `AWS::IAM::Role`
- `TigerBeetleCompletionProcessorQueueMapping`: `AWS::Lambda::EventSourceMapping`

The template includes these resources for the
[seven named authentication routes](API_GATEWAY.md#public-http-contract).

- `AuthenticationFunction` uses ARM64 `provided.al2023`, 128 MB of memory, and a
  15-second Lambda timeout. It runs outside the optional WireGuard VPC attachment
  and uses HTTPS to reach GitHub, regional Secrets Manager, and DynamoDB.
- Its generated `AuthenticationFunctionRole` has CloudWatch execution logging
  and `secretsmanager:GetSecretValue` scoped to the two configured secret ARNs.
  Its DynamoDB permissions are `GetItem`, `PutItem`, and `UpdateItem` scoped
  to the `PendingSignInTable` ARN.
- Seven Lambda invocation grants restrict API Gateway to this account, this
  API's `$default` stage, and the individual authentication methods and paths.
- `PendingSignInTable` is an on-demand DynamoDB table with String partition
  key `id` and TTL on numeric `expires_at`. The function receives the generated
  physical table name in `PENDING_SIGN_IN_TABLE_NAME`.

When `EnableWireGuardGateway=true`, the template also creates:

- `TigerBeetleProcessorSecurityGroup`: `AWS::EC2::SecurityGroup`
- `TigerBeetleProcessorEgressOnlyInternetGateway`: `AWS::EC2::EgressOnlyInternetGateway`
- `TigerBeetleProcessorSqsIpv6Route`: `AWS::EC2::Route`
- `WireGuardGatewaySecurityGroup`: `AWS::EC2::SecurityGroup`
- `WireGuardGatewayRole`: `AWS::IAM::Role`
- `WireGuardGatewayInstanceProfile`: `AWS::IAM::InstanceProfile`
- `WireGuardGatewayLaunchTemplate`: `AWS::EC2::LaunchTemplate`
- `WireGuardGatewayInstance`: `AWS::EC2::Instance`
- `WireGuardGatewayElasticIp`: `AWS::EC2::EIP`
- `WireGuardGatewayElasticIpAssociation`: `AWS::EC2::EIPAssociation`
- `WireGuardLambdaRoute`: `AWS::EC2::Route`

Every gateway resource and output is conditional. The internal
`RetainTigerBeetleProcessorVpcCleanupResources` parameter temporarily keeps
`TigerBeetleProcessorEgressOnlyInternetGateway`, `TigerBeetleProcessorSqsIpv6Route`,
`TigerBeetleProcessorSecurityGroup`, the required `VpcId` and `LambdaRouteTableId`
values, and the TigerBeetle processor role's EC2 network-interface policy during a
setup-script detach or reconfiguration transition. In steady disabled state,
the TigerBeetle processor has no VPC attachment or EC2 network-interface
permissions, and the empty gateway parameter defaults create no gateway or
cleanup resources.

The gateway security group admits public IPv4 UDP/51820 and private TCP/3000
from `LambdaSubnetCidr`; it allows IPv4 egress for bootstrap, SSM, and tunnel
traffic. The launch template creates one ARM64 Amazon Linux network interface
in the public subnet, requires IMDSv2, and bootstraps a routed `wg0` interface
at `10.200.0.1/24`. The instance has source/destination checking disabled. Its
Elastic IP and the Lambda-subnet route to `10.200.0.0/24` follow the
stack-managed instance lifecycle.

The intake and query functions share the runtime, architecture, memory,
three-second timeout, basic logging policy, PASETO configuration, and
operations-table environment value:

```yaml
Runtime: provided.al2023
Handler: bootstrap
Architectures:
  - arm64
MemorySize: 128
Timeout: 3
Policies:
  - AWSLambdaBasicExecutionRole
Environment:
  Variables:
    LAMBDA_PRINCIPAL: !Ref LambdaPrincipal
    OPERATIONS_TABLE_NAME: !Ref OperationsTable
    PASETO_PUBLIC_KEY: !Ref PasetoPublicKey
```

The intake function additionally receives the queue URL under the exact
operation-routing keys `TigerBeetleQueue` and `SeatReservationQueue` and the following table-write and
queue-send permissions:

```yaml
Policies:
  - Version: "2012-10-17"
    Statement:
      - Effect: Allow
        Action:
          - dynamodb:PutItem
        Resource: !GetAtt OperationsTable.Arn
      - Effect: Allow
        Action:
          - sqs:SendMessage
        Resource:
          - !GetAtt TigerBeetleQueue.Arn
          - !GetAtt SeatReservationQueue.Arn
Environment:
  Variables:
    TigerBeetleQueue: !Ref TigerBeetleQueue
    SeatReservationQueue: !Ref SeatReservationQueue
```

The query function receives its own inline policy containing only
`dynamodb:GetItem` for this stack's operations table. It does not receive
`TigerBeetleQueue` or any SQS permission.

The TigerBeetle processor function uses the same `provided.al2023` ARM64 runtime, 128 MB
memory, a 15-second timeout, and basic logging policy. It has no Function URL
or authentication configuration. Its explicit role grants queue-scoped
polling permissions for `TigerBeetleQueue` and `TigerBeetleAccountLookupQueue` and `sqs:SendMessage` only for
`TigerBeetleCompletionQueue` and `SeatReservationCompletionQueue`. It has no DynamoDB permission. When the gateway is enabled,
the role also receives the six EC2 network-interface actions required by a
VPC-attached Lambda. The function receives `COMPLETION_QUEUE_URL` plus the
TigerBeetle settings.

Only TigerBeetle processor is attached to `LambdaSubnetId`. Its VPC configuration sets
`Ipv6AllowedForDualStack: true`, its stack-managed security group allows IPv4
TCP/3000 only to `10.200.0.2/32` and IPv6 TCP/443 to `::/0`, and
`AWS_USE_DUALSTACK_ENDPOINT=true` makes the AWS SDK select the regional public
SQS dual-stack endpoint. SAM creates the VPC's EIGW and an TigerBeetle processor
`::/0` route in `LambdaRouteTableId`. The externally supplied VPC, subnets,
route table, IPv6 associations, DNS settings, and network ACL remain outside
the stack.

The Completion processor function uses `provided.al2023`, ARM64, 128 MB, and a 15-second
timeout. It has no Function URL, authentication configuration, or VPC
attachment. Its explicit role can poll only `TigerBeetleCompletionQueue` and can call
only `dynamodb:UpdateItem` on `OperationsTable`. It reads
`OPERATIONS_TABLE_NAME` and `METRICS_STACK_NAME` from the environment.

Both seat processors use `provided.al2023`, ARM64, 128 MiB and a 15-second
timeout, with basic CloudWatch logging, no Function URL and no VPC attachment.
Their mappings use a batch size of 10, with zero batching delay and
`ReportBatchItemFailures`. `ScalingConfig.MaximumConcurrency` allows up to eight
concurrent Seat Submission invocations and four concurrent Seat Completion
invocations. When a mapping reaches its limit, additional messages wait in its
queue. Both functions draw from the Region's unreserved Lambda concurrency.
See [SQS queue settings and retention](#sqs-queue-settings-and-retention) for
source retention and retry exhaustion.

The stack owns the Operations CloudWatch dashboard and four metric filters
on the Operations API access log group. All five SQS event source mappings
enable `EventCount` metrics.

| Function | Table permissions | Queue permissions |
| --- | --- | --- |
| Seat submission | `GetItem`/`PutItem`/`Query` on Events; `GetItem`/`UpdateItem` on the selected counter table | Poll `SeatReservationQueue`. Publish to `TigerBeetleQueue`, `TigerBeetleAccountLookupQueue`, and `SeatReservationCompletionQueue`. |
| Seat completion | `GetItem`/`UpdateItem` on Events and Operations | Poll seat completions |

Polling grants `sqs:ReceiveMessage`, `sqs:DeleteMessage` and
`sqs:GetQueueAttributes` on the source queue. Seat completion has no counter
access, and native processing has no DynamoDB access. Atomic creation
finalization and coherent readback use underlying item permissions, as described in
[DynamoDB transaction authorization](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/transaction-apis-iam.html).
Events and Operations share this stack's account and Region.

Submission receives `EVENTS_TABLE_NAME`, `LEDGER_COUNTER_TABLE_NAME`,
`LEDGER_COUNTER_ID`, `TigerBeetleQueue`, `TigerBeetleAccountLookupQueue`, and
`SeatReservationCompletionQueue`. It validates all three destination queue URL bindings
at startup.
Completion receives `EVENTS_TABLE_NAME` and `OPERATIONS_TABLE_NAME`. Neither
seat function receives a native cluster ID or links the native client.

`ExistingLedgerCounterTableName` defaults to empty, creating the owned
`LedgerCounterTable`; a physical name references an existing table in this
account and Region. The referenced table retains its data and owner lifecycle;
SAM creates no resource for it. `LedgerCounterId` defaults to
`global`, accepts 1–128 ASCII bytes (alphanumeric first, then alphanumeric,
`.`, `_`, `-`), and is exported as `LEDGER_COUNTER_ID`. Runtime validates Number
`high_water` as bounded u32; DynamoDB schema does not enforce non-key numeric
bounds. Operations retains its existing `id` key and 24-hour TTL; Events and
counter tables have no TTL. There is no implicit counter initialization.

Outputs expose both seat function names/ARNs, both seat queue URLs,
`SeatEventsTableName`, actual owned or referenced `LedgerCounterTableName`,
and configured `LedgerCounterId`. Share the physical table and ID across every
deployment and native cluster requiring one sequence. Public SeatReservation
Bodies, Context and Events carry no counter selector.

Deployment credentials need CloudFormation, Lambda, SQS, IAM role/pass-role and
owned-table management permissions separately from runtime roles. Explicit
counter setup needs `PutItem`/`GetItem` on the intended counter table; submission
cannot initialize it. Utility discovery needs the CloudFormation reads described
below. Template validation and mocks establish neither live IAM nor connectivity
and do not authorize deployment.

The least-privilege boundary is deliberate: intake creates an Operation and
routes `"name":"TigerBeetle"` to `TigerBeetleQueue`; query reads the table;
TigerBeetle processor consumes both execution queues and publishes results to
`TigerBeetleCompletionQueue` or seat completion; and
the Completion processor polls `TigerBeetleCompletionQueue` and updates the table. Lambda's managed
event-source pollers consume all five source queues outside the function
environment. Therefore only TigerBeetle processor's AWS SDK `SendMessage` call needs the
VPC SQS egress path. Completion remains outside the VPC and reaches DynamoDB
normally.

`TigerBeetleClusterId` and `TigerBeetleAddresses` populate
`TIGERBEETLE_CLUSTER_ID` and `TIGERBEETLE_ADDRESSES`. Their defaults are `0`
and `10.200.0.2:3000`. The cluster ID must parse as an unsigned 128-bit decimal
integer, and the comma-separated address string must be non-empty, no longer
than 4,096 bytes, and contain no whitespace. The native client performs final
address-syntax validation during cold start. `deploy.sh` exposes matching
`--tigerbeetle-cluster-id` and `--tigerbeetle-addresses` options plus matching
environment overrides.

The `TigerBeetleQueue` mapping delivers up to 50 records with a one-second batching
window. The `TigerBeetleAccountLookupQueue` mapping delivers up to ten records
with a zero-second batching window. The processor uses the same configured
execution limit for both queues. Each mapping allows two concurrent invocations,
for up to four concurrent TigerBeetle processor invocations across both queues.
Additional work waits in the corresponding queue when its mapping is busy.
Warm processors retain native clients across invocations. Monitor client-session
errors, processing errors, and queue backlog under load. Both mappings remain
enabled when the managed WireGuard gateway is disabled. Operators must provide another trusted
route to the configured TigerBeetle address or accept timeout-driven
partial-batch retries. Each record is a minimal Processor Message with canonical `operation_id`,
trusted `tenant`, JSON `body`, explicit `context` and `processor_grants`, and an optional internal
`result_queue`. The JSON omits `internal_ulid` when the in-memory `u128` is zero. A nonzero value
is a canonical uppercase ULID string. Invalid envelopes acknowledge without native
work. Intake omits the route and exposes no route field to external callers. Internal Bodies may
contain up to 98,304 bytes of compact JSON; public intake stays at 4,096 bytes. Context permits
4,096 compact JSON bytes, Processor Grants permit 512 compact JSON bytes, tenant permits 1–64
decoded UTF-8 bytes, and routes permit 2,048
decoded bytes. Compact envelopes and pre-parse raw messages are capped at 115,328 bytes.
SQS request and Lambda event wrapping add escaping outside that envelope. The native processor
carries tenant and Context unchanged on every output, including diagnostics, without interpreting them.

The executor validates and admits complete command lists, then submits account creations,
eligible transfer creations, and lookups. It retains native statuses and observations directly in
its outgoing `body`, without a `type`/`payload` wrapper. See the maintained
[processor contract](TIGER_BEETLE_PROCESSOR.md) for replay and admission rules.

Each fully determined output occupies one SQS message. The input Result Queue overrides
`COMPLETION_QUEUE_URL`. The executor omits the outgoing route. It groups consecutive
outputs to one queue into synchronous requests of up to ten messages and 1 MiB.
Each confirmed success acknowledges its source. A mixed reply retries the failed entries,
and an uncertain reply retries every entry in that request. Either condition stops later
requests across destinations. The executor retries unpublished work and stops starting
requests when one second remains. An in-flight request can consume that margin.

TigerBeetleCompletionProcessor uses a batch size of one, with zero batching delay and
`ReportBatchItemFailures`. Its mapping sets `ScalingConfig.MaximumConcurrency`
to 4. Additional results wait in the completion queue when four invocations are
in flight. The processor interprets each native result body and computes the
stored terminal Result. First-member `exists` with a linked-failed suffix
indicates successful replay. Other definite creation rejections, skipped
transfers, missing lookups and admission diagnostics produce FAILURE.
The executor retains chain classification needed to decide whether transfers can run.

For each valid result, the final processor issues an ID-only conditional `UpdateItem`
requiring stored `SUBMITTED`.
A successful write sets `COMPLETED`, the existing `{type,payload}` Result, the actual write-time
`last_updated`, and `expires_at` exactly 86,400 seconds later. No read or tenant/hash comparison
is required. Missing/already completed items acknowledge as conflicts, preserving the first Result.
The persisted Result remains limited to 96 KiB including its wrapper; malformed native bodies or
bodies too large to wrap produce deterministic failure diagnostics. Executor admission reserves
room for that wrapper. Malformed message envelopes acknowledge without writes; allocation and
transient DynamoDB failures retry the individual message.

The Completion processor uses a 15-second timeout and 128 MiB of memory and runs
outside the VPC. See [SQS queue settings and retention](#sqs-queue-settings-and-retention)
for the visibility timeout.

Per-message routing uses the executor's existing send grants on
`TigerBeetleCompletionQueue` and `SeatReservationCompletionQueue`. Adding an
internal processor destination requires an explicit send grant and appropriate
queue policy. An unauthorized override fails publication and follows normal retries.
Each published entry is one SQS message. The destination queue's
[event source mapping](#sqs-queue-settings-and-retention) delivers one record per
TigerBeetle Completion invocation and up to ten per Seat Completion invocation.
Count logical outbound requests and accepted entries independently when comparing
cost and latency.

`OPERATIONS_TABLE_NAME` contains the CloudFormation-generated physical table
name. Intake, query, and the Completion processor initialize the Operation persistence
module around an AWS configuration and reuse their clients and HTTP pools
across warm invocations. Intake also initializes one reusable SQS sender. On
each valid POST it rejects the exact reserved operation name `Completion`, then
appends `Queue` to any other case-sensitive operation name and resolves that
environment key before persistence; `"name":"TigerBeetle"` therefore resolves
`TigerBeetleQueue`. TigerBeetle processor validates
`COMPLETION_QUEUE_URL`, initializes the fixed-queue SQS module, and retains one
TigerBeetle client across warm invocations. Missing or invalid cold-start
configuration prevents the affected Lambda from handling invocations. The
local persistence and queue command implementations use the same modules and
contracts.

All four SQS processors set `max_connection_idle_ms = 60_000` on their AWS
SDK clients. Warm invocations can reuse direct connections to DynamoDB and SQS.
Before sending a request, the SDK discards connections idle for at least 60
seconds and opens a fresh connection if needed. This happens within the first
attempt. Proxied requests use the SDK's ordinary pooling.

Startup validation makes no DynamoDB or SQS request. A missing, empty, or
oversized intake route mapping returns HTTP 400 before persistence or send. A
missing table or insufficient DynamoDB permission is discovered by a POST persistence request
and returned by intake as a sanitized HTTP 500. A query DynamoDB request or
service failure returns a sanitized HTTP 503, while a malformed stored item or
unexpected failure returns HTTP 500. A missing queue, insufficient
`SendMessage` permission, or another SQS send failure is returned as a
sanitized HTTP 503. The executor uses `SendMessageBatch` under the destination's
`sqs:SendMessage` permission. A missing queue, denied request or lost response keeps
the entire affected request and the unpublished suffix retryable. Confirmed successes
in earlier requests or a valid mixed reply stay acknowledged.
Completion discovers a missing table, insufficient `UpdateItem` permission,
or another DynamoDB service failure while processing an entry and retries the
single Completion message.

The second intake inline-policy statement grants that function only
`SendMessage` access to this stack's TigerBeetle queue. The handler sends a
compact Processor Message containing the trusted tenant, Processor Grants, null Context, and original
Body, and has no receive, delete, purge, or queue-management permissions. TigerBeetle processor
receives a poller policy scoped to both execution queues and a `SendMessage` policy scoped to
both Completion queues.
Completion receives its separate Completion queue-scoped poller policy and
table-scoped `UpdateItem`; neither role grants queue-management access. The
`queue.sh` command uses the local caller's AWS identity and does not expand any
Lambda role. Its `receive` command competes with the selected queue's enabled
event source mapping. Both execution queues feed TigerBeetle processor.
`TigerBeetleCompletionQueue` feeds the Completion processor.

`TigerBeetleQueue` has that exact fixed physical name. CloudFormation generates
the account lookup and Completion queue names. Renaming the fixed queue resource
replaces it and deletes any messages left in the old queue under its delete policy.

### SQS queue settings and retention

All five source queues are standard SQS queues with four-day retention. Each
event source mapping uses `ReportBatchItemFailures` and enables `EventCount`.

| Source queue | `BatchSize` | Window (seconds) | Lambda `SQS_BATCH_SIZE` |
| --- | ---: | ---: | ---: |
| `TigerBeetleQueue` | 50 | 1 | 50 |
| `TigerBeetleAccountLookupQueue` | 10 | 0 | 50 |
| `TigerBeetleCompletionQueue` | 1 | 0 | 1 |
| `SeatReservationQueue` | 10 | 0 | 10 |
| `SeatReservationCompletionQueue` | 10 | 0 | 10 |

`template.yaml` sets these values directly. Both execution mappings invoke the
same Lambda, so the lookup mapping delivers at most 10 records even though the
processor accepts 50. Only `TigerBeetleQueue` has a nonzero batching window.
With very low queue traffic, Lambda can wait up to 20 seconds before invoking
the processor. [AWS SQS batching behavior](https://docs.aws.amazon.com/lambda/latest/dg/with-sqs.html)

Each processor reads `SQS_BATCH_SIZE` at cold start as a positive decimal record
count. Missing, malformed, zero or overflowing values fail initialization.
The processor handles up to the smaller of the delivered count and this setting.
All six queues have a 20-second visibility timeout. The visibility timer starts
when SQS delivers a message to the poller. The SQS processors have 15-second
Lambda timeouts, leaving five seconds for batching, dispatch, and acknowledgment
when an invocation uses its full time budget. A message can become eligible for
redelivery if it is still in flight when its visibility timeout expires.

At either 20 or 50, the one-second Execution window and 15-second timeout leave
four seconds for dispatch and acknowledgement under nominal timing. A slow poll,
throttle or delayed acknowledgement can exhaust that margin. Monitor repeated
message IDs even on low-traffic runs. AWS recommends six function timeouts plus
the batching window for retry headroom, or 91 seconds here. The comparison uses
the existing 20-second setting. [AWS SQS visibility and batch configuration](https://docs.aws.amazon.com/lambda/latest/dg/services-sqs-configure.html)

Lambda's 6 MiB synchronous input quota includes escaped SQS bodies, receipt
handles, system attributes and message attributes. Fifty seat reservations fit
in the local fixture. A delivery of maximum escaped envelopes can reach the
quota sooner. Use the delivered count when calculating batch fill.
[Lambda quotas](https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html)

Each source queue allows three receives, including the initial receive, before
SQS moves an exhausted message to the shared standard `DeadLetterQueue`. The DLQ
has one-day retention and no redrive policy, consumer, or automatic replay.
After transfer, expiration uses the original enqueue time. A message
that transfers after two hours has about 22 hours left. A message that transfers
at one day old or older is already eligible to expire. Source queue retention
continues to apply before transfer. [Amazon SQS dead-letter queue retention](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/setting-up-dead-letter-queue-retention.html)

Exhausted messages expire without reconciliation. An Operation can remain
`SUBMITTED`, and previously committed native effects remain intact.
[Stack cleanup](#13-delete-the-sam-stack) deletes all six queues and their contents.

### Operations table

The operations table uses on-demand `PAY_PER_REQUEST` billing and has one
string partition key named `id`. It has no sort key, secondary indexes,
streams, provisioned capacity, or explicit table name. Native DynamoDB TTL is
enabled on `expires_at`. Point-in-time recovery is explicitly disabled, and
omitting `SSESpecification` selects DynamoDB's default AWS-owned encryption.

The DynamoDB item contract enforced by `src/operation_persistence.zig` is:

| Attribute | DynamoDB type | Contract |
| --- | --- | --- |
| `id` | `S` | Always present; partition key; canonical lowercase hyphenated Operation UUID. |
| `internal_ulid` | `S` | Server-generated nonzero `u128` on create. Stored as a canonical 26-character uppercase ULID. Reads map an omitted attribute or the all-zero string to `0`. |
| `tenant` | `S` | Always present; server-owned valid UTF-8; 1 to 64 bytes. |
| `name` | `S` | Always present. |
| `state` | `S` | One of `SUBMITTED` or `COMPLETED`. |
| `last_updated` | `N` | Unix epoch seconds. |
| `expires_at` | `N` | Exactly 86,400 seconds after `last_updated`; DynamoDB TTL attribute. |
| `hash` | `S` | 64-character lowercase BLAKE3-256 hexadecimal value. |
| `result` | `S` | `COMPLETED` only; compact tagged envelope with exactly uppercase `type` and non-null `payload`; complete envelope at most 98,304 UTF-8 bytes (96 KiB). |

The Operation hash covers only the fixed-order JSON envelope containing
`tenant`, `name`, and `body`.
The body is parsed once into an arena-owned `std.json.Value` and serialized
directly into the hash stream, so insignificant whitespace and equivalent
string escapes do not change the hash, while object member order remains
significant. The `id`, `internal_ulid`, `state`, `last_updated`, `expires_at`, and `result`
fields are excluded. Lambda derives tenant exclusively from the verified
PASETO `sub` claim. The persistence `create` command accepts it only through
`--tenant`; caller-supplied Operation JSON cannot set it. One lifetime arena
owns each Operation's tenant, strings, and nested body or result Values for a
persistence command or Lambda POST.

The reference envelope
`{"tenant":"tenant-a","name":"echo","body":{"message":"hello","count":2}}`
has lowercase BLAKE3-256 digest
`d271e3bd560113d2b82e42dfc46be33fb90b43d7f4b12114f3da4888eae445d4`.

Never persist `body`. The 98,304-byte full-envelope `result` bound is an application-enforced
constraint because DynamoDB and CloudFormation cannot enforce a per-attribute
size limit. Completed result input and its compact serialization, including
both `type` and `payload`, must fit the bound. The adapter serializes
caller-provided tagged results into fixed request buffers and validates them
immediately before persistence; TigerBeetle processor builds one of its bounded success or
failure envelopes. On reads, the adapter
parses the stored string once into the caller's arena and requires the string
to equal the compact reserialization, rejecting malformed, duplicate-key,
explicit-null, incorrectly tagged, oversized, or noncanonical items. Creates use
`attribute_not_exists(id)` and request `ALL_OLD` when that condition fails. A
failed create condition succeeds as an idempotent retry only when the returned
item has the requested tenant and Operation hash, regardless of its current
state; otherwise it is an Operation conflict. Reads are strongly consistent.
Read-modify-write updates condition on the previously read snapshot, including
the old `expires_at`, preserve `id`, `internal_ulid`, `tenant`, `name`, and `hash`, and return
and validate `ALL_NEW`. A submitted Operation may refresh as `SUBMITTED` or
transition once to `COMPLETED`; every completed Operation is immutable,
including a same-outcome refresh. New items and every successful update set
`expires_at` to `last_updated + 86,400`.
Result-size validation remains in the application rather than a DynamoDB
condition expression. The Completion processor uses the separate relaxed
ID-only update described above; the strict snapshot-based update interface
remains available to local persistence callers.

Tenant is server-owned metadata, part of idempotency identity, and the query
authorization boundary. UUIDs and the `id` partition key remain globally
scoped, so reusing a UUID under another tenant changes the hash and returns an
Operation conflict. Query performs the globally keyed `GetItem`, then returns
the Operation only when its stored tenant equals the verified PASETO subject.
Missing and cross-tenant items are indistinguishable `404 Not Found` responses.
No tenant-scoped key or secondary index is introduced.

DynamoDB TTL deletion is asynchronous. An item becomes eligible for deletion
at `expires_at` but may remain readable until DynamoDB removes it.
CloudFormation configures TTL, so the Lambda role does not need an additional
DynamoDB control-plane permission.

The Operation HTTP API uses Lambda proxy payload format 2.0 and the AWS-generated
HTTPS hostname. Its `$default` stage adds no stage prefix. Exactly `POST /operations`
and `GET /operations/{id}` invoke the separate Intake and Query functions.
The stack includes GitHub sign-in routes. Configure browser origins to enable CORS.
[Browser sign-in and CORS](#browser-sign-in-and-cors)
Unsupported public methods and paths receive native gateway `404` responses without
invoking a handler; gateway errors keep their own body formats. Direct handler
invocations retain their existing method checks and `Allow` headers.

`OperationsApiUrl` is the common HTTPS origin. No public Function URL resources,
public URL grants, or former endpoint output aliases are declared. The API and its
invocation grants are stack-owned and are deleted through normal stack cleanup.
The default stage applies separate configurable rate and burst targets to each
named route; polling initially has a larger allowance than submission. All callers
share each route's allowance. These are best-effort targets subject to account/Region
constraints, not tenant quotas, a hard cost limit, or a guarantee of downstream
processor capacity. No separate aggregate API-wide quota is configured. See
[route throttle configuration](#route-throttle-configuration) for defaults and overrides.
The stage writes structured JSON access logs to `OperationsApiAccessLogGroup`.
The delivery policy exists before the API and stage are created and is deleted
with the stack. It uses one CloudWatch Logs resource-policy slot in the account
and Region. The deployment identity needs log-group/retention and resource-policy
lifecycle permissions, plus the
[HTTP API log-delivery setup permissions](https://docs.aws.amazon.com/apigateway/latest/developerguide/http-api-logging.html#http-api-logging-permissions).
The service delivery grant covers only this group's streams; Lambda execution
roles receive no additional permissions. See [API access logs](#inspect-api-access-logs)
for discovery and the selected fields. Existing function
names, memory, timeouts, runtime, execution policies, and thread settings are preserved.
`LambdaPrincipal` configures only the `LAMBDA_PRINCIPAL` environment variable; it
does not change gateway invocation permissions or authenticate HTTP callers.

`PasetoPublicKey` is a required parameter that configures the
`PASETO_PUBLIC_KEY` used by the handler to verify PASETO v4.public bearer
tokens.

## 5. Preserve the intake function name and choose deployment values

The template defaults to:

```text
intake-lambda
query-lambda
authentication-lambda
tiger-beetle-processor
tiger-beetle-completion-processor
seat-reservation-processor
seat-reservation-completion-processor
```

They are controlled by `IntakeFunctionName`, `QueryFunctionName`, `AuthenticationFunctionName`,
`TigerBeetleProcessorName`, `TigerBeetleCompletionProcessorName`,
`SeatReservationProcessorName`, and `SeatReservationCompletionProcessorName`.
Before updating an existing stack, resolve the current intake physical name and
reuse it exactly:

```sh
intake_function_name="$(
  aws cloudformation describe-stack-resource \
    --stack-name aws-lambda-zig-demo \
    --logical-resource-id IntakeFunction \
    --query StackResourceDetail.PhysicalResourceId \
    --output text \
    --profile dev \
    --region ca-central-1
)"
printf '%s\n' "$intake_function_name"
```

Pass that value as `IntakeFunctionName`. `deploy.sh` performs the same preflight
and stops before building or deploying if the requested name differs. An absent
stack is accepted as a first deployment. This guard prevents accidental intake
function replacement during routine updates.

For a first deployment with no stack, set `intake_function_name=intake-lambda`
before using the direct SAM commands below.

The `LambdaPrincipal` parameter defaults to:

```text
*
```

You can keep the default or override it during deployment to set the
`LAMBDA_PRINCIPAL` environment variable.

Generate a signing key pair if you do not already have one:

```sh
zig-out/bin/paseto keygen
```

Export only the printed public key in the deployment shell:

```sh
export PASETO_PUBLIC_KEY='<public-key-from-keygen>'
```

`PasetoPublicKey` has no default. Deployment must provide it, and tokens must
be signed by the corresponding private key.

Full deployments also require `GitHubClientId`, `GitHubClientSecretArn`, and
`PasetoSigningKeySecretArn`. Set the corresponding environment variables before
running the deployment examples. [GitHub deployment configuration](#direct-github-token-exchange)

The optional gateway parameters are:

| Parameter | Meaning |
| --- | --- |
| `EnableWireGuardGateway` | `true` enables the gateway; defaults to `false`. |
| `RetainTigerBeetleProcessorVpcCleanupResources` | Internal `wireguard-gateway-setup.sh` lifecycle switch; retains the stack-owned EIGW, IPv6 route, TigerBeetle processor security group, required VPC/route-table values, and ENI permissions between detach and cleanup phases. Defaults to `false`. |
| `VpcId` | Existing VPC containing both supplied subnets; its IPv6 CIDR association remains externally managed. |
| `GatewayPublicSubnetId` | Existing public subnet for the EC2 gateway. |
| `LambdaSubnetId` | Distinct existing subnet for the TigerBeetle processor; its IPv6 `/64` association remains externally managed. |
| `LambdaRouteTableId` | Effective external route table for `LambdaSubnetId`; SAM adds its TigerBeetle processor routes. |
| `LambdaSubnetCidr` | Primary IPv4 CIDR of `LambdaSubnetId`; it must not overlap `10.200.0.0/24`. |
| `WireGuardPrivateKeyParameterName` | Absolute path of the external gateway-private-key SSM `SecureString`. |
| `WireGuardPrivateKeyParameterVersion` | Exact positive version to retrieve; defaults to `1`. |
| `WireGuardGatewayPublicKey` | Padded Base64 public key matching the stored gateway private key. |
| `WireGuardWorkstationPublicKey` | Padded Base64 public key matching the workstation private key. |
| `WireGuardAmiId` | Concrete pinned ARM64 AMI ID; required when enabled, otherwise defaults to empty. |
| `WireGuardInstanceType` | ARM64 gateway instance type; defaults to `t4g.nano`. |

### Route throttle configuration

Full deployment configures the following settings on the `$default` stage:

| Route | SAM rate parameter (requests/second) | Default | SAM burst parameter | Default |
| --- | --- | ---: | --- | ---: |
| `POST /operations` | `SubmissionThrottlingRateLimit` | 200 | `SubmissionThrottlingBurstLimit` | 40 |
| `GET /operations/{id}` | `QueryThrottlingRateLimit` | 600 | `QueryThrottlingBurstLimit` | 120 |

The template sets reserved concurrency to 50 for Intake and 150 for Query.
These settings dedicate 200 executions from the regional Lambda quota and cap
each function at its reservation. The deployment Region needs room for both
reservations and the regional unreserved minimum. With the standard AWS
minimum of 100 unreserved executions and no other reservations, the regional
quota must be at least 300. Apply the settings with a full stack update.
[AWS Lambda concurrency quotas](https://docs.aws.amazon.com/lambda/latest/dg/lambda-concurrency.html#concurrency-quotas)

`deploy.sh` accepts `SUBMISSION_THROTTLING_RATE_LIMIT`,
`SUBMISSION_THROTTLING_BURST_LIMIT`, `QUERY_THROTTLING_RATE_LIMIT`, and
`QUERY_THROTTLING_BURST_LIMIT` environment overrides. Explicit command-line options
take precedence over those values. Rates accept nonnegative decimal numbers;
burst capacities require nonnegative integers. An explicitly empty value is rejected.
The helper passes all four settings on every full deployment, using the table's
defaults when unset; it does not inherit throttle values saved in `samconfig.toml`
or read previous stack throttle values. Repeat custom values in the environment or
options on later full deployments to retain them.

For example, apply route throttles to an existing stack with a
[SAM template update](#sam-template-updates):

```sh
./deploy.sh --sam --profile dev --region ca-central-1 --stack-name aws-lambda-zig-demo \
  --submission-throttling-rate-limit 12.5 --submission-throttling-burst-limit 25 \
  --query-throttling-rate-limit 60 --query-throttling-burst-limit 120
```

For direct SAM deployment, supply these same four SAM parameter names through
`sam deploy --guided` or add them to the existing `--parameter-overrides` list;
SAM can save them in local `samconfig.toml` for later direct SAM deployments.
Keep all other required parameters when supplying that list. Both a full deployment
and `--sam` apply throttle changes. `--dev` syncs function code, ignores throttle
environment values, and rejects explicit throttle options. `--cleanup` also
rejects those options.

[AWS documents route throttles](https://docs.aws.amazon.com/apigateway/latest/developerguide/http-api-throttling.html)
as best-effort targets with account/Region constraints. Local template and mocked
helper tests establish the declared settings and parameter propagation, not
deployed enforcement. Traffic validation requires separate authorization and a
bounded experiment; the configured rate is not an exact rejection threshold.

### Pin the gateway image

The gateway helper accepts `--wireguard-ami-id` (or `WIREGUARD_AMI_ID`).
Selection order is CLI, environment, saved concrete stack ID, then discovery
of the latest Amazon Linux 2023 ARM64 image on first enablement. Discovery
occurs only when no image is saved or supplied. Newly selected images must
be available ARM64 images in the selected region. Dry runs defer AMI lookup.
Ordinary `./deploy.sh` preserves the saved ID; changes to the public SSM
latest-image parameter no longer cause gateway replacement during Lambda updates.
Direct SAM deployments must supply a concrete `WireGuardAmiId` when enabling
the gateway. Completed teardown clears the saved pin.

Use `./deploy.sh` for Lambda updates. To intentionally upgrade the
image, run `./wireguard-gateway-setup.sh --wireguard-ami-id '<new-ami-id>'`.
A different image causes EC2 replacement and temporary WireGuard interruption.

### Provision and validate the external dual-stack topology

The recommended development topology keeps an existing internet-routed subnet
for the EC2 gateway and uses a distinct private subnet in the same availability
zone for TigerBeetle processor. The Lambda subnet has no automatic public IPv4 assignment
and uses an explicitly associated route table. The VPC, subnets, route table,
route-table association, IPv6 CIDR associations, DNS attributes, and network
ACL are operator-owned prerequisites. Neither the SAM template nor
`wireguard-gateway-setup.sh` creates, changes, or deletes them.

Before enablement, the topology must satisfy all of these constraints:

- The gateway subnet and Lambda subnet are distinct, in the same VPC and
  availability zone, and neither IPv4 CIDR overlaps `10.200.0.0/24`.
- The gateway subnet's effective route table has an active `0.0.0.0/0` route
  to an internet gateway.
- The VPC has an active IPv6 CIDR association. The Lambda subnet has exactly
  one active IPv6 `/64`, contained by exactly one active VPC IPv6 allocation.
- `enableDnsSupport` and `enableDnsHostnames` are both enabled on the VPC.
- `LambdaRouteTableId` is the Lambda subnet's effective route table. Before
  first enablement it has no `::/0` route and the VPC has no attached EIGW.
  During reconfiguration, any such route and EIGW must be the current stack's
  `TigerBeetleProcessorSqsIpv6Route` and `TigerBeetleProcessorEgressOnlyInternetGateway`.
- The Lambda subnet's effective network ACL allows outbound IPv6 TCP/443 and
  the corresponding inbound TCP/1024-65535 response traffic. A clearly denying
  policy is rejected; a valid but nontrivial ordered policy produces a warning
  and requires operator verification.
- The route table has no conflicting `10.200.0.0/24` route. The current
  stack-owned WireGuard route is accepted during an in-place reconfiguration.

Use live queries immediately before enablement and keep the returned values in
the operator session rather than documentation:

```sh
vpc_id='<vpc-id>'
gateway_subnet_id='<gateway-public-subnet-id>'
lambda_subnet_id='<lambda-subnet-id>'
lambda_route_table_id='<lambda-route-table-id>'

aws ec2 describe-vpcs \
  --vpc-ids "$vpc_id" \
  --query 'Vpcs[0].[VpcId,Ipv6CidrBlockAssociationSet]' \
  --output json \
  --profile dev \
  --region ca-central-1
aws ec2 describe-subnets \
  --subnet-ids "$gateway_subnet_id" "$lambda_subnet_id" \
  --query 'Subnets[].[SubnetId,VpcId,AvailabilityZone,CidrBlock,Ipv6CidrBlockAssociationSet]' \
  --output json \
  --profile dev \
  --region ca-central-1
aws ec2 describe-vpc-attribute \
  --vpc-id "$vpc_id" \
  --attribute enableDnsSupport \
  --profile dev \
  --region ca-central-1
aws ec2 describe-vpc-attribute \
  --vpc-id "$vpc_id" \
  --attribute enableDnsHostnames \
  --profile dev \
  --region ca-central-1
aws ec2 describe-route-tables \
  --route-table-ids "$lambda_route_table_id" \
  --query 'RouteTables[0].[RouteTableId,VpcId,Associations,Routes]' \
  --output json \
  --profile dev \
  --region ca-central-1
aws ec2 describe-egress-only-internet-gateways \
  --filters "Name=attachment.vpc-id,Values=$vpc_id" \
  --output json \
  --profile dev \
  --region ca-central-1
aws ec2 describe-network-acls \
  --filters "Name=association.subnet-id,Values=$lambda_subnet_id" \
  --output json \
  --profile dev \
  --region ca-central-1
```

If the selected VPC does not yet have IPv6, allocation is an operator-side
address-plan decision. One possible AWS-provided allocation starts with:

```sh
aws ec2 associate-vpc-cidr-block \
  --vpc-id "$vpc_id" \
  --amazon-provided-ipv6-cidr-block \
  --profile dev \
  --region ca-central-1
```

Wait for that association to become active, select one unused `/64` from it,
and associate that exact block with the Lambda subnet:

```sh
lambda_subnet_ipv6_cidr='<unused-vpc-ipv6-subnet-cidr/64>'
aws ec2 associate-subnet-cidr-block \
  --subnet-id "$lambda_subnet_id" \
  --ipv6-cidr-block "$lambda_subnet_ipv6_cidr" \
  --profile dev \
  --region ca-central-1
```

Do not run those mutations against a shared VPC until its address plan and
routing consumers have been reviewed. If DNS attributes are disabled, enable
them as a separate, operator-approved VPC change. The helper intentionally
fails rather than altering these shared settings.

For a new dedicated Lambda subnet, select unused IPv4 and IPv6 CIDRs in the
gateway subnet's availability zone, disable automatic public IPv4 assignment,
create a dedicated route table, and explicitly associate it. Keep the returned
subnet, route-table, and association IDs in the operator session. The helper
can discover the effective route table, but explicit topology makes ownership
and later cleanup easier to audit.

On first enablement, the deployment creates the stack-owned EIGW and adds
`TigerBeetleProcessorSqsIpv6Route` with destination `::/0` to the supplied route table.
A VPC supports only one EIGW, so an existing unmanaged EIGW is a hard conflict;
there is no EIGW-ID template parameter and no import workflow. SAM also adds
the separate `10.200.0.0/24` route for TigerBeetle. It does not remove or
alter any operator-owned NAT route, internet-gateway route, VPC/subnet IPv6
association, or unrelated route.

After disabling or deleting the stack, the supplied VPC, subnets, route table,
route-table association, IPv6 allocations, DNS settings, and network ACL
remain. Delete a dedicated external subnet or route table only as a separate
operator action after verifying that TigerBeetle processor and all other workloads are
detached. Never remove a shared IPv6 association merely because this stack was
torn down.

### SQS egress security and cost tradeoff

TigerBeetle processor's Completion `SendMessage` call uses outbound-only public IPv6 HTTPS
through the EIGW. The security group allows TCP/443 to `::/0`, so the network
boundary is broader than PrivateLink's private-only reachability and endpoint
policy. The TigerBeetle processor role's queue-scoped `sqs:SendMessage` permission is the
service authorization boundary. The demo accepts that tradeoff to avoid an SQS
interface endpoint and its fixed hourly and data-processing charges. No SQS
interface endpoint, endpoint security group, private-DNS setting, or endpoint
policy is part of this design.

An EIGW has no fixed hourly or processing charge, unlike an SQS interface
endpoint or NAT Gateway. Ordinary AWS charges still apply, including data
transfer where applicable, SQS requests, Lambda, the EC2 WireGuard gateway,
and its public IPv4/Elastic IP.

### Create the workstation key

The workstation private key remains workstation-owned and is never generated
or stored by AWS deployment tooling. Create it in a protected directory and
keep the private file for the workstation configuration in section 7:

```sh
wireguard_key_dir="$(mktemp -d "${TMPDIR:-/tmp}/aws-lambda-zig-wireguard.XXXXXX")"
chmod 700 "$wireguard_key_dir"
(
  umask 077
  wg genkey >"$wireguard_key_dir/workstation.private"
  wg pubkey <"$wireguard_key_dir/workstation.private" \
    >"$wireguard_key_dir/workstation.public"
)
wireguard_workstation_public_key="$(tr -d '\n' <"$wireguard_key_dir/workstation.public")"
```

Never put the workstation private key in `template.yaml`, a command line,
shell history, an environment passed to either deployment helper, stack parameters or
outputs, documentation, or the repository.

### Default gateway keypair managed by `wireguard-gateway-setup.sh`

For stack `aws-lambda-zig-demo`, the helper uses these external parameters:

| Value | Default parameter | Type |
| --- | --- | --- |
| Gateway private key | `/applications/aws-lambda-zig-demo/wireguard/gateway-private-key` | `SecureString`, encrypted with `alias/aws/ssm` |
| Gateway public key | `/applications/aws-lambda-zig-demo/wireguard/gateway-public-key` | `String` |

The paths follow `/applications/${STACK_NAME}/wireguard/...` for another stack
name. Parameter Store reserves names beginning with `aws` or `ssm`, ignoring
case, so `wireguard-gateway-setup.sh` and `template.yaml` reject custom paths with either prefix.
If both
exist, `wireguard-gateway-setup.sh` validates their types and the public-key format and uses the
current private version. If neither exists, it requires `wg`, generates the
pair under `umask 077` in a mode-0700 temporary directory, creates both without
`--overwrite`, and removes the directory on success or failure. The private
value is supplied through a mode-0600 `--cli-input-json file://...` request,
never a command argument or environment variable. If the second creation
fails, the helper rolls back only the private parameter created by that
invocation.

The two parameters are operator-owned, survive gateway disablement and stack
deletion, and are never overwritten or rotated implicitly. A lone parameter is
treated as an error and is left untouched. Repair it by deriving and creating
the missing matching value, or delete the lone value and let `wireguard-gateway-setup.sh`
generate a new pair. Do not combine an existing half with newly generated key
material.

If the private parameter exists and the public parameter is missing, derive
the public key without writing or printing the private value, then create the
missing `String` without `--overwrite`:

```sh
private_parameter_name="/applications/${STACK_NAME:-aws-lambda-zig-demo}/wireguard/gateway-private-key"
public_parameter_name="/applications/${STACK_NAME:-aws-lambda-zig-demo}/wireguard/gateway-public-key"
repaired_gateway_public_key="$(
  aws ssm get-parameter \
    --name "$private_parameter_name" \
    --with-decryption \
    --query Parameter.Value \
    --output text \
    --profile dev \
    --region ca-central-1 |
    wg pubkey
)"
aws ssm put-parameter \
  --name "$public_parameter_name" \
  --description 'WireGuard gateway public key' \
  --type String \
  --value "$repaired_gateway_public_key" \
  --profile dev \
  --region ca-central-1
```

If only the public parameter exists, its private key cannot be reconstructed.
Restore the exact private value from a protected backup, or delete the lone
public parameter and rerun first enablement to create a fresh pair. Wrong types
or a malformed public value likewise require an intentional operator repair;
the helper will not overwrite them.

### Manual gateway pair for direct SAM or a custom path

Direct `sam deploy` does not run helper discovery, generation, validation, or
stack-value reuse. Generate and store the gateway pair first, then pass every
WireGuard template parameter explicitly. The following uses a custom path and
keeps the private value out of the argument list:

```sh
wireguard_parameter_name='/applications/<stack-name>/wireguard/gateway-private-key'
wireguard_public_parameter_name='/applications/<stack-name>/wireguard/gateway-public-key'
(
  umask 077
  wg genkey >"$wireguard_key_dir/gateway.private"
  wg pubkey <"$wireguard_key_dir/gateway.private" \
    >"$wireguard_key_dir/gateway.public"
  {
    printf '{"Name":"%s","Description":"WireGuard gateway private key","Type":"SecureString","KeyId":"alias/aws/ssm","Value":"' \
      "$wireguard_parameter_name"
    tr -d '\r\n' <"$wireguard_key_dir/gateway.private"
    printf '"}\n'
  } >"$wireguard_key_dir/private-put.json"
)
wireguard_parameter_version="$(
  aws ssm put-parameter \
    --cli-input-json "file://$wireguard_key_dir/private-put.json" \
    --query Version \
    --output text \
    --profile dev \
    --region ca-central-1
)"
wireguard_gateway_public_key="$(tr -d '\r\n' <"$wireguard_key_dir/gateway.public")"
aws ssm put-parameter \
  --name "$wireguard_public_parameter_name" \
  --description 'WireGuard gateway public key' \
  --type String \
  --value "$wireguard_gateway_public_key" \
  --profile dev \
  --region ca-central-1
printf 'Recorded SSM parameter version: %s\n' "$wireguard_parameter_version"
```

These create-only commands intentionally omit `--overwrite`. If either path
already exists, stop and inspect the pair rather than replacing it. The
gateway private key remains only in the external `SecureString`; securely
remove the local gateway files after the direct deployment is configured.

## 6. Deploy with SAM guided mode

Use `./deploy.sh` for guarded full deployments and ordinary redeployments. The
direct SAM commands below describe manual setup; they bypass the helper's
[durable-data guards](#durable-data-guards-and-first-time-counter-setup).

Run:

```sh
sam deploy --guided \
  --template-file template.yaml \
  --profile dev \
  --region ca-central-1 \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides \
    IntakeFunctionName="$intake_function_name" \
    QueryFunctionName=query-lambda \
    TigerBeetleProcessorName=tiger-beetle-processor \
    TigerBeetleCompletionProcessorName=tiger-beetle-completion-processor \
    SeatReservationProcessorName=seat-reservation-processor \
    SeatReservationCompletionProcessorName=seat-reservation-completion-processor \
    LedgerCounterId=global \
    LambdaPrincipal='*' \
    GitHubClientId="$GITHUB_CLIENT_ID" \
    GitHubClientSecretArn="$GITHUB_CLIENT_SECRET_ARN" \
    PasetoSigningKeySecretArn="$PASETO_SIGNING_KEY_SECRET_ARN" \
    PasetoPublicKey="$PASETO_PUBLIC_KEY"
```

Recommended guided answers:

```text
Stack Name: aws-lambda-zig-demo
AWS Region: ca-central-1
Parameter IntakeFunctionName: <existing-physical-name-or-intake-lambda>
Parameter QueryFunctionName: query-lambda
Parameter SubmissionThrottlingRateLimit: 200
Parameter SubmissionThrottlingBurstLimit: 40
Parameter QueryThrottlingRateLimit: 600
Parameter QueryThrottlingBurstLimit: 120
Parameter TigerBeetleProcessorName: tiger-beetle-processor
Parameter TigerBeetleCompletionProcessorName: tiger-beetle-completion-processor
Parameter LambdaPrincipal: *
Parameter PasetoPublicKey: <public-key-from-keygen>
Parameter GitHubClientId: <OAuth App client ID>
Parameter GitHubClientSecretArn: <GitHub client secret ARN>
Parameter PasetoSigningKeySecretArn: <PASETO signing key secret ARN>
Confirm changes before deploy: Y
Allow SAM CLI IAM role creation: Y
Disable rollback: N
Save arguments to configuration file: Y
SAM configuration file: samconfig.toml
SAM configuration environment: default
```

`CAPABILITY_IAM` is required for the Lambda and optional gateway IAM roles.

After the first guided deployment, SAM can reuse `samconfig.toml`, so future
deployments are usually:

```sh
sam deploy --profile dev --region ca-central-1
```

An enabled guided deployment can save account-specific VPC, subnet, route
table, and SSM parameter identifiers in `samconfig.toml`. Treat that file as
local deployment state and do not commit it with live values.

Equivalent non-interactive deployment command:

```sh
sam deploy \
  --template-file template.yaml \
  --stack-name aws-lambda-zig-demo \
  --profile dev \
  --region ca-central-1 \
  --capabilities CAPABILITY_IAM \
  --resolve-s3 \
  --no-confirm-changeset \
  --no-fail-on-empty-changeset \
  --parameter-overrides \
    IntakeFunctionName="$intake_function_name" \
    QueryFunctionName=query-lambda \
    TigerBeetleProcessorName=tiger-beetle-processor \
    TigerBeetleCompletionProcessorName=tiger-beetle-completion-processor \
    SeatReservationProcessorName=seat-reservation-processor \
    SeatReservationCompletionProcessorName=seat-reservation-completion-processor \
    LedgerCounterId=global \
    LambdaPrincipal='*' \
    GitHubClientId="$GITHUB_CLIENT_ID" \
    GitHubClientSecretArn="$GITHUB_CLIENT_SECRET_ARN" \
    PasetoSigningKeySecretArn="$PASETO_SIGNING_KEY_SECRET_ARN" \
    PasetoPublicKey="$PASETO_PUBLIC_KEY"
```

The preceding commands leave a new or already-disabled stack disabled. Do not
use a single direct SAM update to transition an enabled stack to disabled: it
does not perform the required Lambda VPC-detach wait and could remove ENI
permissions too early. Use `wireguard-gateway-setup.sh --disable` for disablement, or manually reproduce
its two phases with `RetainTigerBeetleProcessorVpcCleanupResources=true`, a verified wait
for zero VPC-configured Lambda versions and zero ENIs on the retained security
group, both `VpcId` and `LambdaRouteTableId` preserved, then
`RetainTigerBeetleProcessorVpcCleanupResources=false`. This keeps the EIGW, IPv6 route,
TigerBeetle processor security group, and ENI-management permission until the final phase.
Direct SAM commands also do not perform setup-script subnet
discovery, SSM generation, or enabled-stack reuse.
To enable the gateway in guided mode, supply every opt-in parameter. Use the
variables populated by the manual key workflow above and replace only the
network placeholders:

```sh
sam deploy --guided \
  --template-file template.yaml \
  --profile dev \
  --region ca-central-1 \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides \
    IntakeFunctionName="$intake_function_name" \
    QueryFunctionName=query-lambda \
    TigerBeetleProcessorName=tiger-beetle-processor \
    TigerBeetleCompletionProcessorName=tiger-beetle-completion-processor \
    SeatReservationProcessorName=seat-reservation-processor \
    SeatReservationCompletionProcessorName=seat-reservation-completion-processor \
    LedgerCounterId=global \
    LambdaPrincipal='*' \
    GitHubClientId="$GITHUB_CLIENT_ID" \
    GitHubClientSecretArn="$GITHUB_CLIENT_SECRET_ARN" \
    PasetoSigningKeySecretArn="$PASETO_SIGNING_KEY_SECRET_ARN" \
    PasetoPublicKey="$PASETO_PUBLIC_KEY" \
    EnableWireGuardGateway=true \
    VpcId='<vpc-id>' \
    GatewayPublicSubnetId='<gateway-public-subnet-id>' \
    LambdaSubnetId='<lambda-subnet-id>' \
    LambdaRouteTableId='<lambda-route-table-id>' \
    LambdaSubnetCidr='<lambda-subnet-cidr>' \
    WireGuardPrivateKeyParameterName="$wireguard_parameter_name" \
    WireGuardPrivateKeyParameterVersion="$wireguard_parameter_version" \
    WireGuardGatewayPublicKey="$wireguard_gateway_public_key" \
    WireGuardWorkstationPublicKey="$wireguard_workstation_public_key" \
    WireGuardInstanceType=t4g.nano
```

The equivalent enabled non-interactive command is:

```sh
sam deploy \
  --template-file template.yaml \
  --stack-name aws-lambda-zig-demo \
  --profile dev \
  --region ca-central-1 \
  --capabilities CAPABILITY_IAM \
  --resolve-s3 \
  --no-confirm-changeset \
  --no-fail-on-empty-changeset \
  --parameter-overrides \
    IntakeFunctionName="$intake_function_name" \
    QueryFunctionName=query-lambda \
    TigerBeetleProcessorName=tiger-beetle-processor \
    TigerBeetleCompletionProcessorName=tiger-beetle-completion-processor \
    SeatReservationProcessorName=seat-reservation-processor \
    SeatReservationCompletionProcessorName=seat-reservation-completion-processor \
    LedgerCounterId=global \
    LambdaPrincipal='*' \
    GitHubClientId="$GITHUB_CLIENT_ID" \
    GitHubClientSecretArn="$GITHUB_CLIENT_SECRET_ARN" \
    PasetoSigningKeySecretArn="$PASETO_SIGNING_KEY_SECRET_ARN" \
    PasetoPublicKey="$PASETO_PUBLIC_KEY" \
    EnableWireGuardGateway=true \
    VpcId='<vpc-id>' \
    GatewayPublicSubnetId='<gateway-public-subnet-id>' \
    LambdaSubnetId='<lambda-subnet-id>' \
    LambdaRouteTableId='<lambda-route-table-id>' \
    LambdaSubnetCidr='<lambda-subnet-cidr>' \
    WireGuardPrivateKeyParameterName="$wireguard_parameter_name" \
    WireGuardPrivateKeyParameterVersion="$wireguard_parameter_version" \
    WireGuardGatewayPublicKey="$wireguard_gateway_public_key" \
    WireGuardWorkstationPublicKey="$wireguard_workstation_public_key" \
    WireGuardInstanceType=t4g.nano
```

The repository also includes a scripted shortcut for the same build, package,
validation, and non-interactive deploy flow:

```sh
export PASETO_PRIVATE_KEY='<private-key-from-keygen>'
export PASETO_PUBLIC_KEY='<public-key-from-keygen>'
./deploy.sh
unset PASETO_PRIVATE_KEY
```

Routine `deploy.sh` runs preserve all existing WireGuard-related CloudFormation
parameters, whether the gateway is enabled or disabled. A new stack uses the
template defaults and remains disabled. Gateway flags are rejected by
`deploy.sh`, while gateway-specific environment variables are not read; use
`wireguard-gateway-setup.sh` for gateway configuration changes. The explicit
[`deploy.sh --cleanup` teardown](#13-delete-the-sam-stack) also completes guarded
disablement before deleting owned resources. A routine
deployment also rejects the internal retained-cleanup state until explicit
teardown finishes.

Override the environment value with either form:

```sh
LAMBDA_PRINCIPAL='<lambda-principal>' ./deploy.sh
./deploy.sh --lambda-principal '<lambda-principal>'
```

Override the TigerBeetle processor function name with either supported interface:

```sh
TIGER_BEETLE_PROCESSOR_NAME='<tiger-beetle-processor-name>' ./deploy.sh
./deploy.sh --tiger-beetle-processor-name '<tiger-beetle-processor-name>'
```

Override the Completion processor function name in the same way:

```sh
TIGER_BEETLE_COMPLETION_PROCESSOR_NAME='<tiger-beetle-completion-processor-name>' ./deploy.sh
./deploy.sh --tiger-beetle-completion-processor-name '<tiger-beetle-completion-processor-name>'
```

Both deployment helpers also accept `--seat-reservation-processor-name` and
`--seat-reservation-completion-processor-name`, with matching
`SEAT_RESERVATION_PROCESSOR_NAME` and `SEAT_RESERVATION_COMPLETION_PROCESSOR_NAME`
environment overrides. `--existing-ledger-counter-table-name` (or
`EXISTING_LEDGER_COUNTER_TABLE_NAME`) selects a referenced physical table;
`--ledger-counter-id` (or `LEDGER_COUNTER_ID`) selects its record. CLI values
override environment values. Omitted ID defaults to `global`; explicitly empty
or invalid IDs fail before AWS access. No counter selection derives from native
cluster configuration. Keep both components of every established binding on
deploy, WireGuard enable/reconfigure and disable runs. An omitted existing-table
override preserves SAM's prior parameter on update; it creates an owned table
on a new stack. Omitted counter ID always selects the documented `global`
default, so supply a non-default ID on every full deployment.

For an initial deployment referencing an existing shared binding:

```sh
./deploy.sh --existing-ledger-counter-table-name '<counter-table-name>' --ledger-counter-id '<counter-id>'
```

Full deployment does not verify selected counter setup or guard rebinding yet.
Retain the binding explicitly; changing a cluster does not authorize changing
the table/ID or initializing missing established state.

Both deployment helpers accept all processor name flags, in separate or
`--option=value` form. When using custom names, pass them or export
`TIGER_BEETLE_PROCESSOR_NAME` and `TIGER_BEETLE_COMPLETION_PROCESSOR_NAME` on every deploy,
WireGuard enable, reconfigure, and disable run.

`wireguard-gateway-setup.sh` resolves each gateway value from CLI, then
environment, then a previously enabled stack, then SSM/default discovery.
Enablement is implicit. Assuming the PASETO variables above remain set, the
minimal first enablement needs only the workstation public key when networking
has one valid pair:

```sh
WIREGUARD_WORKSTATION_PUBLIC_KEY="$wireguard_workstation_public_key" \
./wireguard-gateway-setup.sh
```

The helper considers available IPv4 subnets. A gateway candidate has an active
internet-gateway default route. A Lambda candidate is distinct and in the same
VPC and availability zone; it does not need NAT. Its effective route table
must be eligible for stack-owned IPv6 and WireGuard routes. Neither subnet may
overlap `10.200.0.0/24`. An explicit VPC or one subnet
narrows the search. Each constrained subnet is inspected once. If no pair
remains, the helper prints rejection counts for gateway routing, Lambda
route management, CIDR overlap, subnet identity, VPC, and availability
zone. AWS API or malformed-response failures are reported separately instead
of being counted as topology rejections. If multiple pairs remain, the helper
prints every pair and a specific ambiguity error. Use the reported IDs to
constrain that selection:

```sh
./wireguard-gateway-setup.sh \
  --gateway-public-subnet-id '<gateway-public-subnet-id>' \
  --lambda-subnet-id '<lambda-subnet-id>' \
  --wireguard-workstation-public-key "$wireguard_workstation_public_key"
```

`VPC_ID`/`--vpc-id` also constrains candidates. `LAMBDA_SUBNET_CIDR` and
`LAMBDA_ROUTE_TABLE_ID` remain supported as optional assertions: the helper
derives both from AWS and rejects a mismatch. It prints the selected VPC,
availability zone, two subnets, Lambda CIDR, and effective route table.

For a pre-existing custom private parameter, supply the matching pinned
version and gateway public key; custom paths never receive automatic key
generation:

```sh
./wireguard-gateway-setup.sh \
  --wireguard-private-key-parameter-name '<custom-private-parameter-path>' \
  --wireguard-private-key-parameter-version '<matching-version>' \
  --wireguard-gateway-public-key "$wireguard_gateway_public_key" \
  --wireguard-workstation-public-key "$wireguard_workstation_public_key"
```

Re-running `wireguard-gateway-setup.sh` reconfigures the enabled gateway and
reuses unspecified subnet, workstation-key, gateway-key, instance-type, and
pinned private-key-version values. Routine `deploy.sh` runs preserve that state.
Explicit teardown is:

```sh
./wireguard-gateway-setup.sh --disable
```

The detach phase sets
`RetainTigerBeetleProcessorVpcCleanupResources=true`, removing the gateway, Elastic IP,
`10.200.0.0/24` route, and related resources, and detaching TigerBeetle processor from the
VPC. It retains the stack-owned EIGW, `::/0` route, TigerBeetle processor security group,
required `VpcId` and `LambdaRouteTableId` values, and ENI-deletion permission.
The helper then polls for up to 20 minutes until the current function and every
published version have an empty VPC configuration and no Lambda-created ENI
references the retained security group. The cleanup phase sets
`RetainTigerBeetleProcessorVpcCleanupResources=false` only after those checks pass,
removing the IPv6 route, EIGW, retained group, and ENI permission. An EIGW has
no endpoint ENIs, so there is no endpoint-ENI wait branch. A timeout stops
before cleanup; a later
`wireguard-gateway-setup.sh --disable` run recognizes the retained phase and
resumes the same guarded wait. Both external
SSM parameters remain operator-owned. After teardown, a later enablement
recovers the current default SSM pair but does not reuse gateway inputs from the
disabled stack.

Before building, the shared runner validates the TigerBeetle cluster ID and
address list; the setup script also validates gateway syntax. Set
`TIGERBEETLE_CLUSTER_ID` and `TIGERBEETLE_ADDRESSES`, or pass
`--tigerbeetle-cluster-id` and
`--tigerbeetle-addresses`, to override their defaults. A non-dry-run
setup discovers and verifies the topology. It checks the VPC and subnet IPv6
associations, VPC DNS attributes, effective route table, `10.200.0.0/24` and
`::/0` route conflicts, first-enable EIGW conflicts or current stack ownership,
network-ACL behavior, and regional SQS dual-stack availability. Reconfiguration
and cleanup also verify that the retained EIGW and IPv6 route belong to the
current stack. The SQS availability probe requires `sqs:ListQueues`. Preflight
reads SSM parameter metadata without decrypting the private value. It rejects
plainly incompatible or malformed state and warns when an ordered network ACL
needs operator review. The ACL parser recognizes AWS's implicit IPv6 terminal
deny at rule number `32768` while rejecting other out-of-range rule shapes.
`--dry-run` defers gateway discovery, key creation, and topology preflight. The
shared runner can still read missing authentication ARN references from the stack.

`deploy.sh` reads the required `PASETO_PUBLIC_KEY` from the host environment and
passes it as the `PasetoPublicKey` SAM parameter. When post-deploy checks are
enabled, it also requires the corresponding `PASETO_PRIVATE_KEY` to issue a
short-lived test token. It probes matching submission and query routes for
unauthenticated HTTP 401, an authenticated query of a valid UUID with a unique
subject for tenant-safe 404, and authenticated bodyless or invalid submissions
for 400. Wrong methods, the API root, and unmatched paths must return native
gateway 404. The root is not an authentication probe. The private key and test
token are not printed or passed to the Lambda environment. Use
`./deploy.sh --dry-run` with the public key and GitHub deployment settings to run
deployment-input checks, rebuild all seven Lambda zip archives, and validate
`template.yaml` locally.

For deployment, the helper passes the selected SSO profile explicitly to SAM.
Full dry runs use that profile for read-only ARN discovery when needed. See
[AWS SSO authentication](#1-authenticate-with-aws-sso).

Before a live build, the helper queries the existing stack and stops when its
status ends in `_IN_PROGRESS`. If a local SAM waiter or post-deployment check
fails after deployment begins, it queries
CloudFormation with the selected SSO profile and distinguishes an update that is
still running, a terminal CloudFormation failure, and remote success followed
by a local failure. Do not rerun deployment against an active stack. Wait for
CloudFormation to reach a terminal state before retrying; after a bounded VPC
cleanup timeout, a later `wireguard-gateway-setup.sh --disable` run resumes the retained cleanup phase.

After a successful deployment, the shared runner resolves the
`OperationsTable` physical resource, waits for the table to exist, and prints a
concise table summary. It fails unless the table is active, uses on-demand
billing, has only the `id` string partition key, and has no local or global
secondary indexes. It then resolves the `TigerBeetleQueue` physical resource and calls
`GetQueueAttributes` to print a concise SQS summary. This probe verifies that
the deployed queue can be queried but does not enforce SQS attribute values.

For an existing stack with the logical ID `CompletionQueue`, use a
[CloudFormation stack refactor](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/stack-refactoring.html)
to map it to `TigerBeetleCompletionQueue` before a regular stack update.
Confirm in the refactor preview that the mapping preserves the physical queue.
A regular update that changes the logical ID creates a new queue and deletes
the old one, including any messages still on it.

Resolve and inspect `TigerBeetleCompletionQueue` separately when verifying the
complete deployment:

```sh
completion_queue_url="$(
  aws cloudformation describe-stack-resource \
    --stack-name aws-lambda-zig-demo \
    --logical-resource-id TigerBeetleCompletionQueue \
    --query StackResourceDetail.PhysicalResourceId \
    --output text \
    --profile dev \
    --region ca-central-1
)"
aws sqs get-queue-attributes \
  --queue-url "$completion_queue_url" \
  --attribute-names QueueArn VisibilityTimeout MessageRetentionPeriod \
  --output json \
  --profile dev \
  --region ca-central-1
```

Its `VisibilityTimeout` must be `90`. The queue has no public stack output;
resolve its physical URL when needed instead of recording it.

After a successful enablement, the setup script resolves and validates the
gateway endpoint, gateway public key, workstation address, and deployed Lambda
subnet CIDR. It then prints the conditional network outputs and a delimited,
copy-ready peer configuration before the Operation API route checks.

With the public key and GitHub deployment settings exported, use
`./deploy.sh --dry-run --use-local-libs` to build with Zig 0.17-compatible
local dependency checkouts. The `aws_lambda` checkout must support the
0.9.0 SQS API. Set `LOCAL_AWS_LAMBDA_ROOT` to override the default
checkout at `../aws-lambda-zig`.

Both deployment modes run `zig build package` with their selected local and
global caches and any `--use-local-libs` package forks. They validate deployment
configuration, the compiler version, Linux ARM64 bootstraps, and all seven ZIPs;
full deployment also runs both SAM template validation passes. These checks also
run during dry runs, and a failure stops deployment or sync. Formatting, shell
syntax, offline Zig tests, and loopback runtime tests belong to the
separate `./check.sh` gate and CI.

### Durable-data guards and first-time counter setup

Full deployment creates a JSON proposal with
`sam deploy --use-json --no-execute-changeset`.
The helper takes the exact ARN returned by SAM, explicitly reads every page
with `DescribeChangeSet`, and reads that change set's processed template with
`GetTemplate`. It refuses table removal, definite or conditional replacement,
missing/unknown replacement information, key/attribute/TTL changes, ambiguous
table changes, and changes to the table references used by the seat processors.
The processed template must retain the documented schemas and allocator wiring.
Unknown or malformed responses, failed inspection, repeated pagination tokens,
and an unrecognized SAM response stop execution. The helper executes only the
inspected ARN and waits for stack creation or update to finish. An empty SAM
change set succeeds, but does not establish that deployed Lambda code equals
local code after development sync.

An established allocator is the physical table together with its selected
case-sensitive counter ID. Both remain stable through full deployment and
WireGuard controller phases. The helper verifies the owned logical table's
physical identity or the explicit referenced table, the stack's selected ID,
and the proposed parameters and runtime wiring. Switching to another table or
another ID is refused even if the replacement record already exists. Omitting
the referenced-table option preserves a stack's existing reference. A selected
non-default ID must still be supplied with `--ledger-counter-id` or
`LEDGER_COUNTER_ID`; omission defaults to `global`. Native cluster selection is
independent and never initializes, resets, or selects a counter.

Before updating an established binding, normal deployment invokes the shared
counter utility's strongly consistent `read` with an explicit selected ID. It
also verifies setup after successful infrastructure execution. It never invokes
`init` or `allocate`, repairs missing state, or cleans up data before deploying.
A missing, corrupt, or unavailable selected record fails the run while leaving
other counters untouched. Inspect an established allocator failure and recover
its original state; initialization is only for a deliberately new binding.

A first deployment can create the owned table before failing its setup check.
The deployed infrastructure remains available for explicit first-time setup.
For a newly selected binding only, initialize it and repeat the same deployment:

```sh
./ledger-counter.sh --profile dev --region ca-central-1 \
  --stack-name aws-lambda-zig-demo --counter-id global init
./deploy.sh --profile dev --region ca-central-1 --stack-name aws-lambda-zig-demo
```

For an explicitly selected ID, pass that same ID to `init` and to deployment's
`--ledger-counter-id`. Setup uses the shared absent-only insertion at 1000 and
validates existing state without replacing it; the first allocation is 1001.
For a referenced table, its owner can perform first-time setup with the direct
binary before deployment, or use the wrapper after stack outputs exist. All
participants requiring one sequence use the same table/ID across native clusters.

The deployment identity needs `cloudformation:DescribeStacks`,
`cloudformation:DescribeStackResource`, `cloudformation:DescribeChangeSet`,
`cloudformation:GetTemplate`, and `cloudformation:ExecuteChangeSet`, in addition
to its existing packaging/change-set/resource permissions. Counter verification
also needs AWS CLI credential export and `dynamodb:GetItem` on the selected
table. Explicit setup separately needs `dynamodb:PutItem` and `GetItem` on that
table. These operator permissions do not change runtime IAM: seat submission
retains `GetItem`/`UpdateItem` counter access and cannot initialize a counter.
The guards have mocked offline coverage; they do not establish live AWS IAM,
connectivity, or delivery evidence.

### Direct GitHub token exchange

Every stack includes GitHub exchange and managed sign-in. **Any GitHub account**
that authorizes the deployment's OAuth App can obtain a PASETO and submit configured
Operations. Operation Tenant controls access to Operation records. Generic
TigerBeetle commands can look up accounts and submit transfers against known
cluster-wide Resource IDs, subject to the processor's admission checks and
TigerBeetle ledger rules. [TigerBeetle processor contract](TIGER_BEETLE_PROCESSOR.md#framework-boundary)

Before bringing GitHub sign-in to an existing stack, inventory subjects issued
by existing token issuers and check persisted Operations and tenant-owned Seat
Events for `github:<numeric-id>`.
Each such subject belongs to its corresponding GitHub account. For unrelated
uses, stop issuing that subject, assign a new subject outside the reserved
namespace, and rebind or reprovision affected resources under that subject.
Resolve any outstanding Operations with their original owners and verify that
unrelated Operation records have been removed before the update. Allow old
credentials to expire and verify that no unrelated tenant-owned resources
remain accessible under the reserved subjects. A GitHub login rename preserves
the account's numeric ID and tenant.

Register an OAuth App in GitHub's **Settings → Developer settings → OAuth Apps**.
Use the client application's homepage. For direct exchange from a web OAuth
client, register the client's HTTPS callback. For managed browser sign-in,
register the Operations callback described below.
Enable device flow in the OAuth App settings for headless sign-in. Record the
app's public Client ID and generate a client secret.
[GitHub's OAuth App registration guide](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/creating-an-oauth-app)

In Secrets Manager, create two **Other type of secret** entries in the stack's
account and Region. Use the AWS-managed `aws/secretsmanager` key and enter each
value in the **Plaintext** editor as a raw `SecretString`. Store the GitHub client
secret in one entry. In the second, store the padded Base64 value of
`PASETO_PRIVATE_KEY` from the same `zig-out/bin/paseto keygen` pair as the
`PASETO_PUBLIC_KEY` used by Intake and Query. Leave out JSON wrapping, variable
names and trailing newlines. The Lambda reads each current version at exchange
time and verifies the key pair before issuing a token. Use a coordinated full
stack update for a signing key change so that the verifier configuration matches.
Keep values out of deployment arguments, stack outputs and diagnostic logs.
[Secrets Manager GetSecretValue](https://docs.aws.amazon.com/secretsmanager/latest/apireference/API_GetSecretValue.html)

Set `PASETO_PUBLIC_KEY` to the matching public value and export `GITHUB_CLIENT_ID`.
For a first deployment or an offline full dry run, also export both complete
secret ARNs, including their generated six-character suffixes.

On a full redeploy or full dry run, `deploy.sh` fills each missing ARN from the
selected stack's CloudFormation parameters after SSO login. Each nonempty
environment variable takes precedence. The lookup reads ARN references only.

The following example looks up the ARNs by secret name for a first deployment.

```sh
export GITHUB_CLIENT_ID='<OAuth App client ID>'
export GITHUB_CLIENT_SECRET_ARN="$(
  aws secretsmanager describe-secret --secret-id '<GitHub client secret name>' \
    --profile dev --region ca-central-1 --query ARN --output text
)"
export PASETO_SIGNING_KEY_SECRET_ARN="$(
  aws secretsmanager describe-secret --secret-id '<PASETO signing key secret name>' \
    --profile dev --region ca-central-1 --query ARN --output text
)"
./deploy.sh --profile dev --region ca-central-1 --stack-name aws-lambda-zig-demo \
  --no-url-check
```

`--no-url-check` keeps the private key in Secrets Manager for this workflow by
skipping the existing Intake and Query smoke checks that require a host-side
private key. `--dry-run` can be added to validate inputs and packages locally.
With direct SAM deployment, set `GitHubClientId`,
`GitHubClientSecretArn`, `PasetoSigningKeySecretArn`, and the existing
`PasetoPublicKey` parameter on the full stack deployment. Add the browser
settings below for managed browser sign-in.

Discover the origin from the stack, then use its
[`POST /auth/github/exchange` contract](API_GATEWAY.md#direct-github-exchange).
The [Processor Grants exchange](API_GATEWAY.md#processor-grants-exchange)
uses the configured PASETO key pair. To add the route to an existing stack,
use a full SAM stack update to install the API Gateway route and its invocation grant.
`AuthenticationFunctionName` identifies the Lambda for
CloudWatch diagnostics.

```sh
OPERATIONS_API_URL="$(
  aws cloudformation describe-stacks --stack-name aws-lambda-zig-demo \
    --profile dev --region ca-central-1 --output text \
    --query "Stacks[0].Outputs[?OutputKey=='OperationsApiUrl'].OutputValue | [0]"
)"
```

When updating an existing stack, remove the retired `EnableGitHubExchange`
parameter from saved SAM overrides and remove the exchange enable or disable
flag from deployment commands. Supply the required configuration above and run
a full stack update to add any missing authentication resources. The deployment
helper rejects change sets that remove the Pending Sign-in table.

#### Device sign-in binding

Enable device flow in the OAuth App registration. The stack binds both device routes
and the table used by the [headless HTTP flow](API_GATEWAY.md#headless-github-sign-in).
Set `OPERATIONS_API_URL` from the stack output and use the
[terminal sign-in example](API_GATEWAY.md#sign-in-from-a-terminal) to verify
device approval and issue a PASETO.

The managed flows use strongly consistent reads and conditional writes on
the same Pending Sign-in table. The `id` key stores a SHA-256 digest of the
private device code, upstream browser state, or Operations redemption code.
Pending device rows contain the GitHub device code until a terminal transition
or cleanup. Browser rows carry the binding and PKCE data needed to finish the
attempt. The function checks `expires_at_ms` on access and uses conditional
transitions to prevent replay. DynamoDB uses `expires_at` in epoch seconds for
asynchronous cleanup. GitHub access tokens and issued PASETOs stay in the
invocations that use or issue them.

#### Browser sign-in and CORS

1. Pick the HTTPS API origin that callers will use throughout sign-in. For a new
   stack, deploy with the browser callback settings empty to learn its
   `OperationsApiUrl`, or use an existing custom API domain.
   Set the OAuth App's **Authorization callback URL** in GitHub to that origin
   plus `/auth/github/callback`. Supply the same full URL in
   `GITHUB_OAUTH_CALLBACK_URL`. Use that API origin for authorization so the
   browser binding cookie returns to the same host on callback.
   [Custom API domain](#custom-api-domain-and-cloudflare-dns)
2. Set `GITHUB_BROWSER_REDIRECT_URIS` to a JSON array of 1–16 exact HTTPS app
   return URLs, each up to 2,048 bytes. Preserve paths and static queries byte
   for byte. Exclude user info, fragments, and the reserved query names
   `code`, `state`, and `error`, including percent-encoded names. The deploy
   helper checks every supplied URL before deployment. The handler validates
   the entire registration on use. Keep the combined Lambda environment within
   its 4 KB limit.
3. Set `OPERATIONS_BROWSER_ORIGINS` to a comma-separated list of the app's HTTPS
   origins, with lowercase hostnames and any non-default ports. Omit paths,
   trailing slashes, spaces, and wildcards. Callback registration governs the
   navigation destination. The origin list governs which cross-origin fetches
   can read API responses. Set both for a cross-origin app.

```sh
export GITHUB_OAUTH_CALLBACK_URL='https://api.example.com/auth/github/callback'
export GITHUB_BROWSER_REDIRECT_URIS='["https://app.example.com/sign-in.html"]'
export OPERATIONS_BROWSER_ORIGINS='https://app.example.com'
./deploy.sh --profile dev --region ca-central-1 --stack-name aws-lambda-zig-demo \
  --no-url-check
```

With direct SAM deployment, use `GitHubOAuthCallbackUrl`,
`GitHubBrowserRedirectUris`, and `OperationsBrowserOrigins` for those values.
The deploy helper sends nonempty browser settings on full deployments.
On a new stack, omitted browser settings start empty. On an existing stack,
omitted settings preserve previously deployed values. Use a full stack update
for callback and origin changes.

#### Verify browser access

After an authorized full deployment, use the
[browser example](API_GATEWAY.md#browser-caller-example) from a registered
callback on an allowed origin. Confirm that the GitHub round trip reaches
redemption. Choose **Submit and query a lookup** and confirm that the browser
reads the submitted and queried Operation. While signed in, confirm that
neither persistent nor tab-scoped storage contains a PASETO. Reload the page
and confirm that it requires fresh sign-in. Sign in again and choose **Sign
out**, then confirm that the app sends no further authenticated requests.
On completion and denial, confirm that the app removes the returned sign-in
parameters from the URL and clears the verifier and app state from tab storage.
Use the browser's network panel or send the preflights directly.

```sh
api="${OPERATIONS_API_URL%/}" # Use the stack output or the configured custom origin.
app='https://app.example.com'
operation_id='00112233-4455-6677-8899-aabbccddeeff'
preflight() {
  curl -si -X OPTIONS -H "Origin: $1" -H "Access-Control-Request-Method: $2" \
    -H "Access-Control-Request-Headers: $3" "$api$4"
}
preflight "$app" POST content-type /auth/github/redeem
preflight "$app" POST authorization,content-type /operations
preflight "$app" GET authorization "/operations/$operation_id"
preflight 'https://unlisted.example.com' POST content-type /auth/github/redeem
```

The first three preflights should return the app origin, the requested method,
and the requested headers in the corresponding `Access-Control-Allow-*`
headers. The unlisted origin receives no matching allow-origin header. Check
the allow-origin header on the actual redemption, submission, and query
responses as well. With the allowed origin still configured, change the app
callback path or static query in an authorize request. The handler should
return `400` before redirecting to GitHub. Check that submission and query
without a PASETO return `401` even from the allowed origin.

Local SAM validation and mocked deployment tests check declared routes,
permissions, storage, and the CORS policy. Loopback tests exercise the Lambda
wire contract, usage across invocations, and the DynamoDB SDK commands.
Gateway-generated preflights and headers, effective IAM, TTL cleanup, and
GitHub approval require separate checks on an authorized deployment.

### SAM template updates

Use `./deploy.sh --sam` to apply template changes, including Lambda configuration,
from the checkout's `template.yaml` to an existing stack. The script reuses the S3 Lambda packages
referenced by the deployed stack, including object versions where configured.
It skips Zig builds, Lambda package uploads, and Operations API smoke probes.
It automatically checks and executes the CloudFormation change set and waits for
the update to complete. New Lambda packages and changes to Lambda versions,
aliases, layers, or nested stacks require a full deployment.

The mode uses the AWS and SAM CLIs and `jq`. It requires an SSO-backed profile
with access to read and update the stack and stage the SAM template. When a
parameter default in `template.yaml` differs from the deployed
template's default, `--sam` applies the edited value to the existing stack. New
parameters use their template defaults. Other existing parameters retain their
deployed values. The [route throttle options](#route-throttle-configuration) and
their environment variables take precedence over template defaults for those settings.

```sh
./deploy.sh --sam --profile dev --region ca-central-1 --stack-name aws-lambda-zig-demo
```

Add `--dry-run` to create and check the change set for manual inspection. The same
SSO and template staging permissions apply to the dry run.

Remove any batch size overrides from saved SAM configurations. A stack update
applies the [fixed batch settings](#sqs-queue-settings-and-retention) even if
the stack previously used custom sizes. For an existing executor capped at 20,
stage the [Execution batch rollout](#execution-batch-rollout) before applying
the 50-record template. When introducing the account lookup queue, deploy the
queue, mapping, permissions and Seat Submission environment binding before
syncing the updated Seat Submission code.

### Execution batch rollout

CloudFormation updates Lambda configuration and code separately. Both mappings
can invoke the executor between updates. An older binary rejects
`SQS_BATCH_SIZE=50` at cold start, so either queue can incur whole-batch retries.
Use two deployments for an existing stack serving traffic.
[CloudFormation Lambda updates](https://docs.aws.amazon.com/AWSCloudFormation/latest/TemplateReference/aws-resource-lambda-function.html)

1. **Install and verify the executor at 20.** In `template.yaml`, set
   `TigerBeetleProcessorQueueMapping.BatchSize` to 20 and
   `TigerBeetleProcessor`'s `SQS_BATCH_SIZE` to `"20"`. Keep the one-second
   Execution window and Lookup at 10 with a zero-second window. Run a full
   `./deploy.sh` deployment with this edited template. Wait for stack completion,
   verify the deployed code matches the compatible build and confirm both values
   are 20. Check successful cold starts and processing from both queues before
   proceeding. Save this template for the baseline and rollback.
2. **Raise Execution to 50.** Restore both literals to 50 and run
   [`./deploy.sh --sam`](#sam-template-updates) to reuse the verified packages.
   Verify `SQS_BATCH_SIZE=50`, Execution at 50/1 s, Lookup at 10/0 s, both
   concurrency caps at two and partial failure reporting enabled. Verify five outbound
   calls for 50 small outputs to one queue. Confirm per-entry retry IDs and check
   [processor scratch usage](TIGER_BEETLE_PROCESSOR.md#interfaces-and-memory-ownership).

Use a test stack and a fresh Event with 5,000 seats for each authorized load run.
Keep the same build, 128 MiB memory, 15-second timeout and downstream mappings
throughout the comparison. Switch sizes by applying the corresponding template
with `./deploy.sh --sam` and verifying both values after each update.

1. Alternate at least three runs per size with 5,000 closed participants, a 90 s ramp,
   120 s plateau and 30 s drain. Use 200 POST/s and 600 GET/s with bursts of 40 and
   120, one-second polling, 35–45 s before Reserve, 10–20 s before Confirm and a
   200,000-attempt ceiling. Compare low traffic, seconds 60–135 under load and
   whole-run outcomes separately. Group records by request ID and command because
   `SqsBatchMessages` includes Lookup. Count a message once per request and flag IDs
   seen in multiple requests. Match Completion outcomes by Operation UUID. Sum
   `sqs_batch.requests` and `sqs_batch.accepted` separately and compare calls per
   accepted message. Measure queue wait from SQS send to first receive and dispatch
   delay from send to Lambda `START`. Compare actual batch fill, queue delay,
   batch SDK time, Lambda duration and maximum memory, duplicate IDs, partial retries,
   dead letters and downstream queue growth.
2. At comparable arrival rates, require a median of at least 98 publications/s over
   seconds 60–135, a median peak visible backlog under 300 and a median whole-run
   p95 queue wait under five seconds. Each candidate run must finish with 5,000
   confirmations and zero unresolved Operations, timeouts or dead-letter deliveries.
   Keep lookup p95 send-to-START latency within 10% of the matched baseline.
3. **Roll back** on rising retries or a failed gate. With the compatible executor
   installed, apply the saved 20-record template using `./deploy.sh --sam`.
   Wait for stack completion, verify the mapping and environment both read 20,
   and monitor partial retries until the backlog drains. If a binary downgrade
   is necessary, deploy the older package in a separate update at 20. Deferred
   IDs remain subject to the three-receive redrive policy.

### Development code updates

To change a batch size, edit the mapping's `BatchSize` and the processor's
`SQS_BATCH_SIZE` together in `template.yaml`. Set `MaximumBatchingWindowInSeconds`
to 1 for sizes above 10 and 0 otherwise. Keep the shared execution limit at
least as large as the lookup batch. Use `./deploy.sh --sam` only when the
deployed processors support the new settings.

During a CloudFormation update, an event source mapping can temporarily deliver
more records than the function's current `SQS_BATCH_SIZE`. The runtime parses
the full delivery and the function processes up to its current limit in delivery
order. It reports deferred records by SQS message ID alongside ordinary retries in
`batchItemFailures`. Successful records remain acknowledged while the deferred
records use the queue's existing redelivery policy.

Use `./deploy.sh --dev` for compatible code changes on an existing development
stack. Introducing the Operation HTTP API requires a full stack update; code-only
sync does not create routes or replace public invocation infrastructure. The full
update removes the former public Function URLs and grants and creates the API,
route-scoped grants, and `OperationsApiUrl` together. There is no manual URL teardown
or compatibility period. Use separate stacks for separate deployments; the default
API stage is unrelated to development code-update mode.
Use a [SAM template update](#sam-template-updates) for changes to route rate or
burst parameters, access logs, delivery permissions, retention, or the stage log format.

Applying `AuthenticationFunctionName` to a stack with a generated function
name requires a full stack update. CloudFormation replaces the Authentication
Lambda and updates the API Gateway integrations and invocation permissions.
With the default name, new invocations log to `/aws/lambda/authentication-lambda`
and `./lambda_logs.sh authentication` downloads them to `authentication-lambda.log`.
Use the previous function's log group for entries from before the update.
[CloudFormation function name replacement](https://docs.aws.amazon.com/AWSCloudFormation/latest/TemplateReference/aws-resource-lambda-function.html#cfn-lambda-function-functionname)

Establish the seven-function stack with a full deployment first. The helper
requires the seat and authentication function-name outputs before building or
syncing. Run `./check.sh` separately before deployment for the repository test
gate. Plain `./deploy.sh` also runs both SAM validation
passes, controller/WireGuard flow, outputs, smoke checks, and deletion of `.zig-cache-deploy` and
`.zig-global-cache-deploy` on exit.

```sh
# With the private key matching the deployed public key exported for smoke checks:
./deploy.sh --dev --profile dev --region ca-central-1 --stack-name aws-lambda-zig-demo

# Local build/package checks only; no keys, login, AWS inspection, or sync:
./deploy.sh --dev --dry-run
```

Development mode retains `.zig-cache-dev` and `.zig-global-cache-dev` across
successful and failed runs; ordinary deployment does not delete these caches.
Both deployment modes select the local cache with `--cache-dir` and the global
cache with `ZIG_GLOBAL_CACHE_DIR` for every Zig build command. Zig 0.17 does not
accept `--global-cache-dir` for `zig build`.
Development mode checks for Zig 0.17.x and incrementally builds the same
ARM64 targets in `safe` mode and host tools through `zig build package`, using the
selected caches and any Zig 0.17-compatible package forks. It refreshes all seven
prebuilt ZIPs under `zig-out/packages/` and verifies stripped ARM64
bootstraps and root-level archive contents. Both SAM validation passes are skipped.
Build, package-validation, and sync failures fail the run. Repository tests run
separately through `./check.sh`.

After SSO login and the active-stack guard, the helper runs one-shot
`sam sync --code --no-watch --no-dependency-layer` against `template.yaml`, using
the selected stack/profile/Region and exactly `IntakeFunction`, `QueryFunction`,
`TigerBeetleProcessor`, `TigerBeetleCompletionProcessor`,
`SeatReservationProcessor`, `SeatReservationCompletionProcessor`, and
`AuthenticationFunction`. SAM handles the prebuilt ZIPs, unchanged-code
detection, upload, and update waiting. SAM may ask
for its development-stack opt-in on first use; selecting `--dev` automatically
answers that confirmation with a single `Y`. The warning remains visible, and
any further prompt receives EOF. The helper then retains the
existing read-only table/queue summaries, `OperationsApiUrl`, and HTTP probes;
`--no-url-check` skips those HTTP probes and the private-key requirement.
The public key is not required in development mode because the deployed
configuration supplies it. The mode has no measured speed guarantee.

Development sync never invokes the separately authorized
[deployed seat scenarios](#seat-workflow-evidence-and-deployed-scenarios).

Development mode invokes no deployment controller, WireGuard lifecycle action,
or counter setup. It rejects explicit function-name, TigerBeetle configuration,
counter-table/counter-ID, and Lambda-principal flags, lifecycle options including `--cleanup`, and custom
deployment controllers. Environment configuration overrides such as
`PASETO_PUBLIC_KEY`, function names, GitHub settings, and TigerBeetle settings are not applied by
code sync. Use a stack deployment for changes to resources, IAM, and Lambda
environment, runtime, or network settings. Use a full deployment for coordinated
incompatible message-envelope changes to establish a new compatible baseline
before further code-only iterations.

Multi-function code sync is not atomic: a failed run may leave some functions
updated. Synchronized code can differ from the artifact recorded by
CloudFormation. An empty deployment change set or CloudFormation drift status
does not establish code equality. Return to the full deployment path for
infrastructure changes and release checks. See the
[SAM code-sync reference](https://docs.aws.amazon.com/serverless-application-model/latest/developerguide/sam-cli-command-reference-sam-sync.html)
for the AWS CLI behavior.

### PASETO expiration cutover

Coordinate the switch from integer expiration claims to RFC 3339 across
Intake, Query, the Authentication Lambda, and every host `paseto`
CLI installation used for issuance or verification.

1. Pause token issuance and authenticated Operation traffic before updating
   any component. Include host `paseto issue`, GitHub direct exchange,
   device and browser sign-in, and clients calling Intake or Query.
2. Deploy compatible Intake, Query, and Authentication Lambda builds.
   Update the host CLI from the same release. Keep issuance and authenticated
   traffic paused while versions
   are mixed, including across retries after a partial deployment.
3. During the pause, use controlled smoke checks to verify a newly issued
   token with the updated CLI and exercise Intake and Query. Check GitHub
   issuance where enabled and confirm each HTTP route returns `401` for a
   previously valid, correctly signed integer-expiration token.
4. Resume issuance and authenticated traffic after the checks pass. Holders
   of integer-expiration tokens must sign in again or obtain a newly issued
   token.

## 7. Configure and operate the WireGuard gateway

After deployment, SAM prints stack outputs. Look for:

```text
IntakeFunctionName
IntakeFunctionArn
OperationsApiUrl
QueryFunctionName
QueryFunctionArn
TigerBeetleProcessorName
TigerBeetleProcessorArn
TigerBeetleCompletionProcessorName
TigerBeetleCompletionProcessorArn
```

An enabled deployment also emits these conditional outputs:

```text
WireGuardGatewayInstanceId
WireGuardGatewayElasticIp
WireGuardGatewayEndpoint
WireGuardGatewayPublicKey
WireGuardGatewayAddress
WireGuardWorkstationAddress
TigerBeetleEndpoint
```

You can also query it later with CloudFormation:

```sh
aws cloudformation describe-stacks \
  --stack-name aws-lambda-zig-demo \
  --query "Stacks[0].Outputs[?OutputKey=='OperationsApiUrl'].OutputValue" \
  --output text \
  --profile dev \
  --region ca-central-1
```

Read all conditional network outputs without recording their live values in
the repository:

```sh
aws cloudformation describe-stacks \
  --stack-name aws-lambda-zig-demo \
  --query "Stacks[0].Outputs[?OutputKey=='WireGuardGatewayInstanceId' || OutputKey=='WireGuardGatewayElasticIp' || OutputKey=='WireGuardGatewayEndpoint' || OutputKey=='WireGuardGatewayPublicKey' || OutputKey=='WireGuardGatewayAddress' || OutputKey=='WireGuardWorkstationAddress' || OutputKey=='TigerBeetleEndpoint'].[OutputKey,OutputValue]" \
  --output table \
  --profile dev \
  --region ca-central-1
```

`lambda_logs.sh` resolves the selected Lambda's physical name from its stack output.
`persistence.sh` resolves the `OperationsTable` physical resource, while
`queue.sh` resolves the queue logical resource ID supplied by the caller. These
data-plane names are intentionally not public stack outputs. Normal local
command use does not require exporting those values.

### Configure the workstation

Install the workstation private key into the platform's protected WireGuard
configuration using mode `0600` or an equivalent secret-store permission.
Successful enablement prints this delimited, copy-ready configuration with all
public values resolved:

```text
-----BEGIN WIREGUARD PEER CONFIGURATION-----
[Interface]
Address = 10.200.0.2/24
PrivateKey = <wireguard-peer-private-key>

[Peer]
PublicKey = <resolved-gateway-public-key>
Endpoint = <resolved-gateway-elastic-ip>:51820
AllowedIPs = <resolved-lambda-subnet-cidr>
PersistentKeepalive = 25
-----END WIREGUARD PEER CONFIGURATION-----
```

Replace the literal `<wireguard-peer-private-key>` with the private key matching
the `WireGuardWorkstationPublicKey` supplied to setup. The helper never reads,
generates, prints, or persists that peer private key. It omits the configuration
on dry runs, disablement, failed deployment, and missing or malformed required
outputs.

`AllowedIPs` intentionally contains only the Lambda subnet, not the entire
VPC. This installs the return route for traffic whose source is the Lambda
subnet while keeping unrelated VPC traffic out of the development tunnel. The
workstation firewall must permit TigerBeetle TCP/3000 from
`LambdaSubnetCidr`. TigerBeetle must listen on `10.200.0.2:3000` or another
socket that includes the WireGuard interface; binding only to loopback or a
different local interface is insufficient. The gateway performs routing, not
NAT.

### Check the IPv6 SQS egress and routes

Resolve the stack-owned EIGW and verify its CloudFormation status, VPC
attachment, active `::/0` route, unchanged WireGuard route, and TigerBeetle processor
dual-stack configuration:

```sh
eigw_id="$(
  aws cloudformation describe-stack-resource \
    --stack-name aws-lambda-zig-demo \
    --logical-resource-id TigerBeetleProcessorEgressOnlyInternetGateway \
    --query StackResourceDetail.PhysicalResourceId \
    --output text \
    --profile dev \
    --region ca-central-1
)"
lambda_route_table_id='<lambda-route-table-id>'
tiger_beetle_processor_name='<tiger-beetle-processor-name>'

aws cloudformation describe-stack-resources \
  --stack-name aws-lambda-zig-demo \
  --query "StackResources[?LogicalResourceId=='TigerBeetleProcessorEgressOnlyInternetGateway' || LogicalResourceId=='TigerBeetleProcessorSqsIpv6Route'].[LogicalResourceId,ResourceStatus,PhysicalResourceId]" \
  --output table \
  --profile dev \
  --region ca-central-1
aws ec2 describe-egress-only-internet-gateways \
  --egress-only-internet-gateway-ids "$eigw_id" \
  --query 'EgressOnlyInternetGateways[0].[EgressOnlyInternetGatewayId,Attachments]' \
  --output json \
  --profile dev \
  --region ca-central-1
aws ec2 describe-route-tables \
  --route-table-ids "$lambda_route_table_id" \
  --query "RouteTables[0].Routes[?DestinationIpv6CidrBlock=='::/0' || DestinationCidrBlock=='10.200.0.0/24'].[DestinationIpv6CidrBlock,DestinationCidrBlock,EgressOnlyInternetGatewayId,InstanceId,State,Origin]" \
  --output table \
  --profile dev \
  --region ca-central-1
aws lambda get-function-configuration \
  --function-name "$tiger_beetle_processor_name" \
  --query '[VpcConfig,Environment.Variables.AWS_USE_DUALSTACK_ENDPOINT]' \
  --output json \
  --profile dev \
  --region ca-central-1
AWS_USE_DUALSTACK_ENDPOINT=true aws sqs list-queues \
  --max-results 1 \
  --profile dev \
  --region ca-central-1
```

Both CloudFormation resources must have a complete status. The EIGW must have
one attached association to the selected VPC. The `::/0` route must be active,
created by `CreateRoute`, and target that EIGW; the `10.200.0.0/24` route
must still target the WireGuard instance. TigerBeetle processor's VPC configuration must
show `Ipv6AllowedForDualStack: true`, and its environment must show
`AWS_USE_DUALSTACK_ENDPOINT=true`. The SQS probe confirms regional dual-stack
endpoint availability with the operator's identity; it does not expand the
TigerBeetle processor role.
### Check the instance and tunnel

Resolve the instance ID, wait for both EC2 status checks, and confirm that the
instance has registered with Systems Manager:

```sh
gateway_instance_id="$(
  aws cloudformation describe-stacks \
    --stack-name aws-lambda-zig-demo \
    --query "Stacks[0].Outputs[?OutputKey=='WireGuardGatewayInstanceId'].OutputValue | [0]" \
    --output text \
    --profile dev \
    --region ca-central-1
)"

aws ec2 wait instance-status-ok \
  --instance-ids "$gateway_instance_id" \
  --profile dev \
  --region ca-central-1

aws ssm describe-instance-information \
  --filters "Key=InstanceIds,Values=$gateway_instance_id" \
  --query 'InstanceInformationList[0].[InstanceId,PingStatus,PlatformName]' \
  --output table \
  --profile dev \
  --region ca-central-1
```

Start an administrative session through Session Manager. No SSH key or public
TCP/22 ingress is configured:

```sh
aws ssm start-session \
  --target "$gateway_instance_id" \
  --profile dev \
  --region ca-central-1
```

Inside the session, use these checks. Do not print or copy
`/etc/wireguard/wg0.conf`, because it contains the gateway private key:

```sh
sudo systemctl status wg-quick@wg0 --no-pager
sudo wg show wg0
sysctl net.ipv4.ip_forward
ip -4 route
sudo journalctl -u wg-quick@wg0 --no-pager
sudo journalctl -u cloud-final.service --no-pager
sudo tail -n 200 /var/log/cloud-init-output.log
```

On the workstation, activate the interface with the platform's WireGuard tool,
then run `sudo wg show`. A recent handshake and RX/TX counters increasing after
test traffic confirm the encrypted tunnel.

The steady-state workstation `AllowedIPs` deliberately omits the gateway's
`10.200.0.1/32` address, so it rejects gateway-originated inner packets while
accepting forwarded packets from `LambdaSubnetCidr`. For the isolated
EC2-to-workstation diagnostic, temporarily add `10.200.0.1/32` to the
workstation peer's `AllowedIPs`, apply the peer change, run these commands from
the EC2 session, and then restore the documented Lambda-subnet-only value:

```sh
ping -c 3 10.200.0.2
timeout 5 bash -c '</dev/tcp/10.200.0.2/3000'
```

ICMP may be disabled by the workstation firewall; the TCP/3000 result is the
decisive TigerBeetle reachability check.

Inspect the AWS routing and forwarding controls from the operator shell:

```sh
aws ec2 describe-route-tables \
  --route-table-ids '<lambda-route-table-id>' \
  --query "RouteTables[0].Routes[?DestinationCidrBlock=='10.200.0.0/24']" \
  --profile dev \
  --region ca-central-1

aws ec2 describe-instance-attribute \
  --instance-id "$gateway_instance_id" \
  --attribute sourceDestCheck \
  --profile dev \
  --region ca-central-1

aws cloudformation describe-stack-resources \
  --stack-name aws-lambda-zig-demo \
  --query "StackResources[?LogicalResourceId=='TigerBeetleProcessorSecurityGroup' || LogicalResourceId=='WireGuardGatewaySecurityGroup'].[LogicalResourceId,PhysicalResourceId]" \
  --output table \
  --profile dev \
  --region ca-central-1

aws ec2 describe-security-groups \
  --group-ids '<tiger-beetle-processor-security-group-id>' \
    '<wireguard-gateway-security-group-id>' \
  --profile dev \
  --region ca-central-1

aws lambda get-function-configuration \
  --function-name '<tiger-beetle-processor-name>' \
  --query VpcConfig \
  --profile dev \
  --region ca-central-1
```

The route target must be the gateway instance, source/destination checking
must be `false`, the TigerBeetle processor security group must have only the documented
TCP/3000 and TCP/443 egress, and the gateway group must match the documented
ingress and egress. To test reboot recovery, explicitly reboot, wait for status
checks again, reconnect with Session Manager, and repeat the interface and
forwarding checks:

```sh
aws ec2 reboot-instances \
  --instance-ids "$gateway_instance_id" \
  --profile dev \
  --region ca-central-1
aws ec2 wait instance-status-ok \
  --instance-ids "$gateway_instance_id" \
  --profile dev \
  --region ca-central-1
```

### Diagnose failures

| Symptom | Likely cause and next check |
| --- | --- |
| No recent handshake | Confirm workstation WireGuard is running, outbound UDP/51820 is allowed, the endpoint is the current Elastic IP, and the two peers use matching public keys. |
| Bootstrap reports a public-key mismatch | The selected SSM version does not contain the private key matching `WireGuardGatewayPublicKey`; correct the version/public-key pair and redeploy. |
| Handshake succeeds but routed counters do not increase | Check the workstation peer `AllowedIPs = <LambdaSubnetCidr>` and the gateway peer route `10.200.0.2/32`. |
| EC2 reaches neither `10.200.0.2` nor TCP/3000 | Check workstation WireGuard state, local routes, and its firewall before checking AWS. |
| EC2 reaches `10.200.0.2`, but not TCP/3000 | Permit TCP/3000 from `LambdaSubnetCidr` and make TigerBeetle listen on `10.200.0.2:3000` or an inclusive bind address. |
| EC2 works, but Lambda cannot reach the overlay | Confirm the `10.200.0.0/24` VPC route, `SourceDestCheck=false`, TigerBeetle processor VPC attachment, and TCP/3000 security-group egress. |
| TigerBeetle processor cannot publish Completion messages after VPC attachment | Confirm the VPC/subnet IPv6 associations and DNS attributes, the stack-owned EIGW and active `::/0` route, `Ipv6AllowedForDualStack=true`, `AWS_USE_DUALSTACK_ENDPOINT=true`, IPv6 TCP/443 security-group egress, the network ACL response path, and regional SQS dual-stack availability. |
| SSM registration or bootstrap fails | Check gateway-subnet internet routing, the instance role, `cloud-init` logs, and the exact SSM parameter name/version. The role can read only that parameter. |

### Rotate WireGuard keys

`wireguard-gateway-setup.sh` never rotates either parameter implicitly. To rotate the default
gateway pair, generate both values in a new protected directory, update the
private and public parameters back-to-back, and capture the returned private
version. Do not deploy the intermediate state where only one value is updated:

```sh
rotation_private_parameter_name="/applications/${STACK_NAME:-aws-lambda-zig-demo}/wireguard/gateway-private-key"
rotation_public_parameter_name="/applications/${STACK_NAME:-aws-lambda-zig-demo}/wireguard/gateway-public-key"
rotation_key_dir="$(mktemp -d "${TMPDIR:-/tmp}/aws-lambda-zig-wireguard-rotate.XXXXXX")"
chmod 700 "$rotation_key_dir"
(
  umask 077
  wg genkey >"$rotation_key_dir/gateway.private"
  wg pubkey <"$rotation_key_dir/gateway.private" \
    >"$rotation_key_dir/gateway.public"
  {
    printf '{"Name":"%s","Description":"WireGuard gateway private key","Type":"SecureString","KeyId":"alias/aws/ssm","Overwrite":true,"Value":"' \
      "$rotation_private_parameter_name"
    tr -d '\r\n' <"$rotation_key_dir/gateway.private"
    printf '"}\n'
  } >"$rotation_key_dir/private-put.json"
)

rotated_parameter_version="$(
  aws ssm put-parameter \
    --cli-input-json "file://$rotation_key_dir/private-put.json" \
    --query Version \
    --output text \
    --profile dev \
    --region ca-central-1
)"
rotated_gateway_public_key="$(tr -d '\r\n' <"$rotation_key_dir/gateway.public")"
aws ssm put-parameter \
  --name "$rotation_public_parameter_name" \
  --description 'WireGuard gateway public key' \
  --type String \
  --value "$rotated_gateway_public_key" \
  --overwrite \
  --profile dev \
  --region ca-central-1
printf 'Recorded rotated SSM parameter version: %s\n' \
  "$rotated_parameter_version"
```

If the public update fails, retain the protected directory and retry that
exact public value; do not generate another private key or run a deployment.
After both updates succeed, rerun `wireguard-gateway-setup.sh` with
`WireGuardPrivateKeyParameterVersion` set to
`$rotated_parameter_version` and `WireGuardGatewayPublicKey` set to
`$rotated_gateway_public_key`. Update the workstation peer's `PublicKey` to
the same rotated public key. Expect a brief tunnel interruption while both
sides change.

After both SSM updates and the deployment succeed, securely remove
`private-put.json`, `gateway.private`, and `gateway.public`, then remove the
rotation directory. The public key may remain in the shell variable; no private
value was exported.

Changing the SSM values alone does not reconfigure a running instance. The new
private version and matching public key create a launch-template version and replace
the stateless gateway; the Elastic IP and route remain stack-managed and
follow the replacement. To rotate the workstation key, keep its new private
key local, pass only its new public key as `WireGuardWorkstationPublicKey`,
redeploy, and update the workstation interface. Verify a new handshake and
TCP/3000 connectivity after either rotation.

The workstation-initiated handshake, routed TCP/3000 connection, TigerBeetle processor
Lambda VPC attachment, reboot recovery, and key rotation are cloud acceptance
checks and remain unexecuted until an operator explicitly authorizes and runs
the deployment. Once deployed, a queued valid Operation exercises a real
TigerBeetle account request and transfer request, Completion queue publication,
and the Completion processor's DynamoDB update.

## Custom API domain and Cloudflare DNS

[api-domain.sh](../api-domain.sh) manages a Regional custom domain independently
of SAM and `deploy.sh`. It requires Bash 3.2+, AWS CLI v2, `jq` and curl, an
existing deployed `OperationsApi` HTTP API, and access to the domain's Cloudflare
DNS zone. It makes no Cloudflare API calls. Run setup only when authorizing AWS
resource changes:

```sh
./api-domain.sh setup api.example.com
./api-domain.sh setup api.example.com --profile dev --region ca-central-1
```

The interface is `./api-domain.sh <setup|verify> <domain> [options]`: command and
domain are positional, options follow the domain, and `--domain` is rejected.
`--profile` and `--region` override `AWS_PROFILE` and `AWS_REGION`; absent these,
AWS CLI defaults apply. There is no hardcoded profile or Region. The helper
resolves the account and Region from the selected stack before managing domain
resources. `--stack-name` defaults to `STACK_NAME` or `aws-lambda-zig-demo`,
`--stage` defaults to literal `$default`, and `--mapping-key` defaults to the
empty root mapping. Use `--help` for all options.

Setup validates the API and existing stage before changes. It reuses a compatible
Regional domain with `TLS_1_2`, API mappings only, and no mutual TLS; incompatible
domains are rejected rather than replaced. An existing domain keeps its attached
certificate; `--certificate-arn` must match it. For a new domain, setup reuses a
unique matching public ACM certificate in the same account and Region, or
requests a public RSA-2048 certificate with DNS validation. Multiple matches
require `--certificate-arn`. Issued public imported or email-validated certificates
can be reused, but their renewal process remains the operator's responsibility.

For a pending certificate, setup prints ACM's exact validation CNAME records and
exits `3`. In Cloudflare, add each record using the printed full **Name** and
AWS-generated **Target**, **DNS only** (grey cloud), and **TTL Auto**. Avoid
appending the zone name twice. If ACM has not yet returned the records, rerun
shortly. Rerunning reuses the pending certificate; after validation succeeds,
setup creates the domain and selected mapping. Domain provisioning can also
return `3`; rerun after AWS reports it ready.

Once AWS setup completes, add the printed traffic CNAME: the full custom hostname
points to the AWS-generated Regional API Gateway domain, with **DNS only** and
**TTL Auto**. Keep the separate ACM validation records permanently. DNS-validated
ACM certificates renew automatically while in use and their validation records
remain available. See [ACM DNS validation](https://docs.aws.amazon.com/acm/latest/userguide/dns-validation.html).
Setup prints the resulting API URL and a verification command. Exit `0` from
setup means AWS configuration completed; HTTPS still needs DNS propagation and
verification.

The HTTP API domain policy is **`TLS_1_2`**, accepting TLS 1.2 and TLS 1.3.
Verification uses curl's TLS 1.2 minimum without an upper-version cap. API mappings
strip the selected prefix before route matching; the named public routes remain
`POST /operations` and `GET /operations/{id}` within the API. See
[HTTP API mappings](https://docs.aws.amazon.com/apigateway/latest/developerguide/http-api-mappings.html).

To change the selected mapping's destination, rerun setup with the desired stack
and stage. Only that mapping is created or repointed; other mappings stay intact:

```sh
./api-domain.sh setup api.example.com --profile dev --region ca-central-1 \
  --stack-name aws-lambda-zig-demo --stage staging --mapping-key staging
./api-domain.sh verify api.example.com --profile dev --region ca-central-1 \
  --stack-name aws-lambda-zig-demo --stage staging --mapping-key staging
```

This produces `https://api.example.com/staging`. The stage must already exist and
have working Lambda invocation permissions. This template grants invocation only
for `$default`; another stage requires separately managed deployment and Lambda
permissions before use. The helper does not create stages or change IAM. The
Events and scenario wrappers' `--api-url` option accepts a root origin only; use
a root mapping with those tools.

The certificate and custom domain are outside application-stack ownership. Stack
replacement or deletion preserves them and their DNS records; rerun setup after
replacing an API to repoint the selected mapping to the new API. The helper has
no deletion command and does not alter `OperationsApiUrl` or the stack template.

Setup needs `cloudformation:DescribeStackResource`, `apigateway:GET` for the API,
stage, domain and mappings, and `acm:DescribeCertificate`. Certificate discovery
also uses `acm:ListCertificates`, and requesting a certificate requires
`acm:RequestCertificate`. Resource creation requires `apigateway:POST` for the
custom domain and mapping; repointing a mapping requires `apigateway:PATCH` on
the selected mapping. First-time Regional domain creation can require
`iam:CreateServiceLinkedRole` for API Gateway's service-linked role. These are
operator permissions; Lambda execution roles receive no additional permissions.
Verification needs only the read permissions and public HTTPS connectivity.

```sh
./api-domain.sh verify api.example.com --profile dev --region ca-central-1
```

Verify checks the attached certificate, HTTP API, stage, selected mapping and
competing mappings that shadow probe paths. `--certificate-arn` optionally asserts
the attached certificate. Through public DNS, with certificate validation, no
proxy, no redirect following and bounded connect/request timeouts, it requires:

- Unauthenticated bodyless `POST /operations`: `401` and `WWW-Authenticate: Bearer`.
- Unauthenticated `GET /operations/<uuid>`: `401` and the same challenge.
- Unsupported `GET /operations`: `404`.

The optional mapping prefix applies to all three probes. No bearer token or
Operation body is sent. Verification performs no AWS mutations and creates no
Operations; invocations can produce ordinary logs and metrics. It distinguishes
DNS, TLS, timeout, mapping, redirect and unexpected-response failures. It does
not verify authenticated submission, processor execution or asynchronous
Completion. Use the [deployed seat scenarios](#seat-workflow-evidence-and-deployed-scenarios)
for that separate evidence. All helper exit codes are: `0` completed setup or
successful verification, `1` operational/verification failure, `2` invalid
configuration, `3` pending certificate validation or AWS resource readiness.
`bash tests/api_domain_test.sh` establishes reconciliation and probe behavior
with external commands mocked, without live AWS or DNS validation.

## Publish the Operations API schema

Deploy [template-openapi-schemas.yaml](../template-openapi-schemas.yaml) first
with stack name `openapi-schemas` in the same AWS account and Region as
Operations. The stack exports `openapi-schemas-DistributionDomainName` for
`template.yaml`. It creates a private, encrypted S3 bucket and a CloudFront
distribution that uses signed origin requests to read the schema objects,
`/.well-known/api-catalog`, `/llms.txt`, and `/docs/seat-reservations.md`.
Hosting can incur S3 and CloudFront usage charges. CloudFormation protects the
export while Operations imports it. If the hosting stack is deleted after
the import is removed, CloudFormation retains the bucket and its snapshots.

The commands below target the development deployment. Update the schema hosting
stack and publish its files before adding the corresponding API routes. Renew
the `dev` SSO session if needed.

```sh
aws sso login --profile dev
aws cloudformation deploy --profile dev --region ca-central-1 \
  --stack-name openapi-schemas --template-file template-openapi-schemas.yaml
AWS_PROFILE=dev AWS_REGION=ca-central-1 ./publish-openapi-schemas.sh
```

The [publisher](../publish-openapi-schemas.sh) uses Bash, `jq`, and AWS CLI v2.
Its `--render` option validates references and emits only the bundled schema
without AWS. The document uses JSON syntax compatible with YAML 1.2 and is
served as `application/yaml`. Publishing requires stack-output discovery, S3
`PutObject` for the schema, catalog, and documentation objects, S3 `GetObject`
for the versioned schema, and CloudFront `CreateInvalidation` and `GetInvalidation`.
Lambda execution permissions are independent of schema publishing.

The publisher reads the stable `MAJOR.MINOR.PATCH` version from `info.version`
and conditionally creates `schemas/<version>/openapi.yaml`. An identical retry
can continue. By default, a different document at the same version fails before
the publisher updates `/openapi.yaml`. After the current schema upload, the
publisher uploads the catalog, the [Seat Reservation API guide](seat-reservations.md),
and then the [agent index](llms.txt). It invalidates all four current URLs in
one CloudFront request. Browsers revalidate those objects on reuse. CloudFront
can cache them for up to five minutes between invalidations. Documentation-only
publishes can reuse the same schema version. If an upload or invalidation fails,
rerun the publisher with the same schema version.

Replacing a snapshot at the same version requires the current `openapi-schemas`
template, whose bucket policy accepts ETag-guarded writes. An older deployment
that requires `If-None-Match` returns an explicit `AccessDenied` on replacement.
Update that hosting stack before retrying the override.

```sh
aws cloudformation deploy --profile dev --region ca-central-1 \
  --stack-name openapi-schemas --template-file template-openapi-schemas.yaml &&
  AWS_PROFILE=dev AWS_REGION=ca-central-1 ./publish-openapi-schemas.sh --force-version
```

The override uses the ETag of the existing snapshot to protect against concurrent
changes to that object. It includes the versioned path alongside the four
current paths in the same CloudFront invalidation. If an override fails after
writing the snapshot, rerun with `--force-version` to refresh all five paths.
Browsers and downstream caches may hold a previously downloaded snapshot for up
to a year.
[CloudFront invalidation](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Invalidation.html)

The publisher prints the schema, catalog, and documentation paths after the
invalidation completes.

After publishing, add any missing discovery and documentation routes to the
existing Operations stack. Start with the deployed CloudFormation template from
`get-template --template-stage Original`. Copy `GET` and `HEAD` for `/llms.txt`
and `/docs/seat-reservations.md` from `Resources.OperationsApi.Properties.DefinitionBody.paths`
in `template.yaml` and keep the deployed artifact references. Include the catalog
and schema paths from the same definition if the stack is missing them. With
`create-change-set`, reuse each existing stack parameter with
`UsePreviousValue`. Wait for the change set
to finish creating and inspect it. Execute it only if the sole resource change
is an in-place modification of `OperationsApi` with
`Replacement: False`. Wait for the stack update to finish before probing the
public URLs.

Probe the AWS-generated origin and each root-mapped custom hostname. Set
`OPERATIONS_API_HOST` to a custom hostname and repeat the block for each
additional hostname. The probe follows the catalog's `service-desc` link for
`/operations` and checks `GET` and `HEAD` on the catalog and documentation.

```bash
(
  set -eu
  export AWS_PROFILE=dev AWS_REGION=ca-central-1 AWS_PAGER=
  schema_probe_dir="$(mktemp -d)"
  trap 'rm -rf "$schema_probe_dir"' EXIT
  aws_origin="$(aws cloudformation describe-stacks --stack-name "${STACK_NAME:-aws-lambda-zig-demo}" \
    --query "Stacks[0].Outputs[?OutputKey=='OperationsApiUrl'].OutputValue | [0]" --output text)"
  case "$aws_origin" in https://*) ;; *) exit 1 ;; esac
  origins=("${aws_origin%/}")
  if [ -n "${OPERATIONS_API_HOST:-}" ]; then
    origins+=("https://$OPERATIONS_API_HOST")
  fi
  version="$(jq -er '.info.version' schemas/operations.openapi.json)"
  catalog_type='application/linkset+json; profile="https://www.rfc-editor.org/info/rfc9727"'
  for origin in "${origins[@]}"; do
    printf 'Checking %s\n' "$origin"
    catalog_url="$origin/.well-known/api-catalog"
    catalog_get="$(curl -fsS -o "$schema_probe_dir/catalog" -w '%{http_code} %{content_type}' "$catalog_url")"
    [ "$catalog_get" = "200 $catalog_type" ]
    catalog_head="$(curl -fsSI -o /dev/null -w '%{http_code} %{content_type} %{size_download}' "$catalog_url")"
    [ "$catalog_head" = "200 $catalog_type 0" ]
    schema_path="$(jq -er '
      .linkset as $links
      | ($links[] | select(.anchor == "/.well-known/api-catalog") | .item[].href) as $api
      | select($api == "/operations")
      | $links[] | select(.anchor == $api) | ."service-desc"[].href
    ' "$schema_probe_dir/catalog")"
    [ "$schema_path" = /openapi.yaml ]
    curl -fsS "$origin$schema_path" -o "$schema_probe_dir/current"
    [ "$(jq -er '.info.version' "$schema_probe_dir/current")" = "$version" ]
    curl -fsS "$origin/schemas/$version/openapi.yaml" -o "$schema_probe_dir/snapshot"
    cmp "$schema_probe_dir/current" "$schema_probe_dir/snapshot"
    for schema_path in /openapi.yaml "/schemas/$version/openapi.yaml"; do
      curl -fsSI "$origin$schema_path" | grep -Ei '^content-type: application/yaml'
    done
    for doc_path in /llms.txt /docs/seat-reservations.md; do
      case "$doc_path" in
        /llms.txt) doc_type='text/plain; charset=utf-8' ;;
        *) doc_type='text/markdown; charset=utf-8' ;;
      esac
      doc_get="$(curl -fsS -o "$schema_probe_dir/doc" -w '%{http_code} %{content_type}' "$origin$doc_path")"
      [ "$doc_get" = "200 $doc_type" ]
      cmp "docs/${doc_path##*/}" "$schema_probe_dir/doc"
      doc_head="$(curl -fsSI -o /dev/null -w '%{http_code} %{content_type} %{size_download}' "$origin$doc_path")"
      [ "$doc_head" = "200 $doc_type 0" ]
    done
    http_status="$(curl -sS -o /dev/null -w '%{http_code}' "$origin/schemas/0.0.0/openapi.yaml")"
    case "$http_status" in 403|404) ;; *) exit 1 ;; esac
  done
)
```

### Restore the current schema from a snapshot

Set `schema_version` to a previously published version and run the following
commands. Restoring the current document only requires changing the S3 object
and expiring its CloudFront cache entry.

```sh
(
  set -eu
  export AWS_PROFILE=dev AWS_REGION=ca-central-1 AWS_PAGER=
  schema_version=1.0.0
  snapshot="$(mktemp)"
  trap 'rm -f "$snapshot"' EXIT
  outputs="$(aws cloudformation describe-stacks --stack-name openapi-schemas \
    --query 'Stacks[0].Outputs' --output json)"
  bucket="$(jq -er '.[] | select(.OutputKey == "SchemaBucketName") | .OutputValue' <<<"$outputs")"
  distribution="$(jq -er '.[] | select(.OutputKey == "DistributionId") | .OutputValue' <<<"$outputs")"
  aws s3api get-object --bucket "$bucket" --key "schemas/$schema_version/openapi.yaml" "$snapshot" >/dev/null
  aws s3api put-object --bucket "$bucket" --key openapi.yaml --body "$snapshot" \
    --content-type application/yaml --cache-control 'public, max-age=0, s-maxage=300, must-revalidate' >/dev/null
  invalidation="$(aws cloudfront create-invalidation --distribution-id "$distribution" \
    --paths /openapi.yaml --query 'Invalidation.Id' --output text)"
  aws cloudfront wait invalidation-completed --distribution-id "$distribution" --id "$invalidation"
)
```

## 8. Test query GET and intake POST

Call the matching routes at the common `OperationsApiUrl` returned by SAM.

```sh
curl -i -L -X POST <OperationsApiUrl>/operations
curl -i -L <OperationsApiUrl>/operations/00112233-4455-6677-8899-aabbccddeeff
```

An unauthenticated request is rejected by the handler:

```text
HTTP/2 401
WWW-Authenticate: Bearer
```

Issue a short-lived token using the private key that corresponds to the
deployed public key:

```sh
token="$(
  PASETO_PRIVATE_KEY='<private-key-from-keygen>' \
    zig-out/bin/paseto issue --subject 'example-user' --ttl-seconds 300
)"
```

POST an Operation JSON document with the same bearer token:

```sh
curl -L \
  -H "Authorization: Bearer $token" \
  -H "Content-Type: application/json" \
  --data \
    '{"id":"00112233-4455-6677-8899-aabbccddeeff",'\
'"name":"TigerBeetle","body":{"message":"hello","count":2}}' \
  <OperationsApiUrl>/operations
```

For a new ID, the handler persists `SUBMITTED`, attaches the body only to the queued
copy sent to SQS, and returns the bodyless persisted Operation output view. It
uses the invocation timestamp for `last_updated` and the 24-hour
expiry, the verified subject as tenant, and the stable hash:

```json
{
  "id": "00112233-4455-6677-8899-aabbccddeeff",
  "tenant": "example-user",
  "name": "TigerBeetle",
  "state": "SUBMITTED",
  "last_updated": 1700000000,
  "expires_at": 1700086400,
  "hash": "a155fdd43dc72aafd9d8914da4af79cfde80983ce96e1eec3bd634d36ce7e80f"
}
```

Read the Operation with the same token subject and UUID:

```sh
curl -L \
  -H "Authorization: Bearer $token" \
  <OperationsApiUrl>/operations/00112233-4455-6677-8899-aabbccddeeff
```

The query performs a strongly consistent read and returns the same compact
bodyless Operation JSON shown above with `Content-Type: application/json`.
`COMPLETED` Operations also include the complete tagged `result`; `SUBMITTED`
Operations do not. The path
must be exactly `/operations/{id}` with one UUID after `/operations/`. Uppercase
hexadecimal is accepted and normalized in output; extra path content is rejected.
Query strings, GET bodies, and gateway metadata cannot supply or alter the ID.
Missing and cross-tenant Operations both return the
same static `404 Not Found` response. DynamoDB request or service failures
return static HTTP 503; malformed items and other unexpected failures remain
sanitized HTTP 500 responses. DynamoDB TTL remains asynchronous, so an item is
readable while it is still stored even after `expires_at`.

The shared AWS adapter accepts named HTTP API and Function URL payload 2.0 event
shapes through the unchanged pinned Lambda runtime. Supporting Function URL events
does not retain public Function URLs. Authentication and method checks precede
body materialization and standard base64 decoding; Query never decodes a body.
Malformed base64 returns `400` only after those checks, and missing bodies retain
`400`. Allocation and internal errors remain sanitized `500` responses. JSON bytes
are passed unchanged to Operation validation. Missing or differing Content-Type is
accepted. The 4,096-byte bound applies to the serialized Operation Body fragment,
including escaping and internal whitespace; the full envelope can be larger.
Successful submissions and queries retain `200`, their existing JSON views, and
matching retry, conflict, tenant authorization, and warm Query cache behavior.

API Gateway can return native `429 Too Many Requests` responses before Lambda
invocation. Their body format is independent of handler errors; callers must not
require the application's error schema. After `429`, back off before retrying
submission or polling, increasing the delay and adding jitter to avoid synchronized
retry bursts. The repository adds no automatic retry policy or new SDK.

After a submission times out, loses its response, or otherwise has an uncertain
outcome, retry with the same Operation UUID, verified tenant, name, and original
Body. Keep that input available and use the same UUID when polling; do not generate
a new UUID for the retry. A matching submitted retry can republish work, so this
does not provide exactly-once execution. Existing Events and seat tooling retain
their current explicit UUID and retry behavior.

The compact SQS JSON includes `operation_id`, `tenant`, `context`, `processor_grants`, and `body`.
Intake copies the stored `u128` Internal ULID, including on a matching retry. It writes a canonical
uppercase ULID string for a nonzero value and omits the JSON key for zero.
Intake supplies the verified PASETO subject as tenant, null Context, the verified grant or null,
and the submitted Body. The DynamoDB item and successful HTTP response omit `body`.
A matching retry whose stored item is still `SUBMITTED` republishes with the current token's grant.
Matching `COMPLETED` retries return the stored Operation directly.

An SQS failure leaves DynamoDB unchanged as `SUBMITTED` and returns only the static
`503 Service Unavailable` response. Intake performs no read or update after
the send. Other DynamoDB, malformed stored-item, and allocation failures remain
sanitized HTTP 500 responses. Reusing the ID for different work or from a
different verified subject returns the static `409 Conflict` response.

Delivery is at least once. The standard queue, acknowledgement loss, and
concurrent `SUBMITTED` retries can create duplicate messages. Consumers must use the
Operation UUID for correlation and stable native Resource IDs for replay. See the maintained
[TigerBeetle processor design](TIGER_BEETLE_PROCESSOR.md) for the Body schema,
validation, execution, Result limits, and recovery contract.

TigerBeetleCompletionProcessor receives one Processor Message per invocation. It interprets the
native Body and conditionally completes the Operation selected by its UUID. Conflicts acknowledge;
transient failures retry that single message. Earlier completed Operations are unaffected.

### Seat workflow evidence and deployed scenarios

Keep these evidence levels separate when recording validation:

| Level | Command and what it establishes |
| --- | --- |
| Authorized local native | `TIGERBEETLE_ADDRESSES=127.0.0.1:3000 zig build test-tigerbeetle` exercises the local replica's funding, reservation bounds, replay, confirmation and expiry. It requires the separately authorized local replica and establishes no cloud delivery or IAM behavior. |
| Deployed | The separately invoked [runner](../seat_scenarios.sh) exercises the selected development stack through its public intake/query and host read utilities. Only an executed, passing run establishes deployed behavior for its covered paths. |

The deployed runner requires six compatible functions on the existing stack.
It exercises `IntakeFunction`, `QueryFunction`, `SeatReservationProcessor`,
`TigerBeetleProcessor`, `SeatReservationCompletionProcessor`, and
`TigerBeetleCompletionProcessor`, with their current queues, mappings, IAM and
runtime configuration. The selected counter binding must already be initialized;
native connectivity and gateway configuration must already work. Build the host
utilities beforehand using the [ordinary build](#2-build-and-package-the-zig-lambdas).
The runner requires Bash 3.2+, jq 1.6+, AWS CLI, curl, and executable
`zig-out/bin/dynamodb`, `events`, and `ledger-counter`. It never builds,
packages, deploys, synchronizes, logs in, or initializes a counter.

Help is credential-free and performs no AWS calls, utility execution, or discovery:

```sh
./seat_scenarios.sh --help
```

Authenticate AWS using your existing environment or profile and export a valid
`PASETO_TOKEN` signed for the deployed public key. Invoking the runner exercises
the selected **development** stack, including creating a Seat Event and reserving
and confirming seats. With the default stack and Region, run:

```sh
./seat_scenarios.sh
```

Command-line options override the environment. Profile selection uses
`AWS_PROFILE`, then `AWS_DEFAULT_PROFILE`, then `PROFILE`, otherwise the AWS CLI's
default credential chain. Region selection uses `AWS_REGION`, then
`AWS_DEFAULT_REGION`, then `REGION`, otherwise `ca-central-1`. `STACK_NAME` defaults
to `aws-lambda-zig-demo`. An inherited profile does not override environment
credentials; explicit `--profile` uses the AWS CLI's explicit profile selection.
The runner exports the resolved credentials through
`aws configure export-credentials --format process`, retaining support for both
session credentials and credentials without a session token.

By default, each invocation creates a private, unique
`.scratch/seat-scenarios.XXXXXX` directory under the current working directory and
prints its path. `OUTPUT_DIR` or `--output-dir` selects an explicit directory,
which must be new and have an existing parent. All selectors remain available:

```sh
./seat_scenarios.sh --profile '<development-profile>' --region ca-central-1 \
  --stack-name '<development-stack>' --output-dir './seat-scenario-run-unique'
```

`--authorize-cloud` is accepted for compatibility and is optional. The runner has
no cloud-inspection dry run. Invalid arguments print the error and usage to stderr
and exit with status 2 before contacting AWS.
Operator access requires `cloudformation:DescribeStacks`,
`cloudformation:DescribeStackResource`, and `dynamodb:GetItem` on the Operations,
Events, and actual counter tables. `PASETO_TOKEN` supplies public handler
authentication; no private key or token-issuance utility is required. Tokens must
remain valid throughout the run. These operator reads do not certify the Lambda
roles' permissions.
AWS endpoint environment overrides are rejected, and AWS CLI configured endpoint
overrides are disabled for discovery. Read utilities receive empty shared config
and credentials files (`/dev/null`) with the exported credentials and explicit
Region; a profile-level SDK endpoint override cannot redirect inspection.

The runner discovers `OperationsApiUrl`, `SeatEventsTableName`,
`LedgerCounterTableName`, and `LedgerCounterId` from the selected stack's outputs.
It discovers `OperationsTable` through its physical resource, since there is no
Operations table-name output. The counter table output works for owned and
referenced tables; the ID output is required even for the default `global`.
Every counter read passes `--counter-id` explicitly to the direct utility, so an
inherited `LEDGER_COUNTER_ID` cannot redirect inspection. No native cluster-ID
discovery participates. Utilities receive the discovered table names, resolved
credentials and selected Region through their environment.

To exercise an existing custom domain instead of the discovered
`OperationsApiUrl`, select its HTTPS origin explicitly:

```sh
./seat_scenarios.sh --profile dev --region ca-central-1 \
  --stack-name aws-lambda-zig-demo --api-url https://api.example.com
```

`--api-url` accepts an optional trailing slash, with no credentials, path prefix,
query string, or fragment. The domain must already map to the selected stack's
API and stage at the root. All public submission, polling, authentication, and
tenant-isolation checks use that origin. Stack discovery and direct table/counter
reads continue using the selected AWS context. Invalid origins fail before AWS
calls or evidence-directory creation. The runner does not configure the domain
or change the stack's `OperationsApiUrl` output.

Each invocation generates six unique Operation UUIDs for the owner workflow.
Creation's UUID is the new Event ID. The owner subject comes from the authenticated
intake response. The owner creates general/premium capacities
3/2 with a 300-second reservation timeout, checks initial availability, reserves two
general seats, checks the hold, confirms it, and checks remaining availability 1/2.
Every terminal public Result is compared against its exact allowed projection,
then read back with `dynamodb read`. `events read` verifies ready metadata and
the allocated ledger; counter reads bracket creation without assuming a gapless
sequence or exclusive allocator use. Missing authentication must produce 401.

Optionally export `PASETO_FOREIGN_TOKEN`, signed for a different subject, to enable
cross-tenant checks and three additional Operations. Issuing another token for the
owner's subject still authenticates the same tenant, even when the token strings
differ. The runner obtains the second token's authenticated subject from its
check-seats intake response and rejects matching subjects before asserting
cross-tenant access is denied. When `PASETO_FOREIGN_TOKEN` is unset, these checks
are skipped and the manifest records `tenant_isolation: "skipped"`. With the second
token, the other tenant sees the owner's Operation as the same static 404 as a missing
Operation, cannot reuse its UUID at intake (409), and receives exact
`event_unavailable` Results for foreign check/reserve/confirm requests. The manifest
records `tenant_isolation: "pending"` until all these checks pass, then `"passed"`.

The entire invocation has a 300-second deadline, including subprocesses; commands
are individually limited to 30 seconds and HTTP requests to 10 seconds without
redirects or automatic retries. Each Operation polls at most 30 times, waiting two
seconds between reads. `--poll-attempts` accepts 1–60, `--poll-seconds` accepts 0–5,
and `--timeout-seconds` accepts 1–300. A stalled command, timeout, unexpected HTTP
status, malformed output, wrong Result or failed utility stops the run nonzero.
There is no automatic resubmission or recovery. These bounds may expose a slow
stack as a failed scenario; inspect it before deciding whether to run again.

The private output directory contains `manifest.json`, validated terminal public
Operations, ready Event metadata, and before/after counter observations. The
manifest records authenticated tenants, generated Operation IDs, tenant-isolation
coverage and `running`, `failed`, or `passed`; failures include stage, Operation
UUID where applicable, and a sanitized
reason. A stopped invocation may retain `running`. Raw service errors, stack outputs,
table names, API origins, credentials, signing keys and bearer tokens are not
captured. Do not redirect AWS discovery/debug output into fixtures or publish local
deployment output. An unrun runner, mocked pass, or incomplete/failed manifest is
**not a passing cloud result**. Record executed revision, time and covered paths
alongside local evidence; this scenario does not prove all IAM permissions,
failure/redelivery paths or deployed recovery.

Each run retains a permanent Event, native accounts/funding and confirmed seat
transfers, consumes at least one ledger value (gaps are allowed), and leaves six
disposable Operations, or nine with the optional cross-tenant checks. These
Operations retain their existing 24-hour TTL. Interrupted runs may retain creating
Events or unconfirmed holds. The runner never resets/decrements
counters, deletes metadata or Operations, or cleans up native state. Unique
identities provide repeatability; cleanup is a separate authorized lifecycle action.
Deleting or expiring an Operation removes the completion/recovery anchor; permanent
Event metadata cannot reconstruct it or authorize repair. Keep local evidence as
needed, without treating it as a durable execution journal.

### Outcome log rollout and manual acceptance

Build, run the complete offline checks, and refresh the Lambda packages using
[the packaging procedure](#2-build-and-package-the-zig-lambdas). Deploy the same
revision across intake, both seat processors and both TigerBeetle processors.
Resume producers once all processor updates are active. Use development sync
after establishing a compatible seven-function stack. Run the acceptance checks manually.
Run cloud updates and scenarios only after
explicit deployment authorization.

Confirmation requests have exactly `command`, `event_id` and `reservation_id`.
Context also carries the submitted posting transfer UUID in `confirmation_id`.
Successful confirmation payloads have exactly `event_id` and `confirmation_id`.
Missing, unknown or malformed request fields receive ordinary schema
validation. Winner readback validates supported Result shapes. Invalid stored
shapes are diagnosed and acknowledged without rewriting Operations. No Event
migration or native connectivity change accompanies this rollout.

After the update, perform these checks manually:

1. With the private key matching the deployed public key already exported, issue
   a fresh token and run the complete seat workflow twice:

   ```sh
   export PASETO_TOKEN="$(zig-out/bin/paseto issue --subject gosha --ttl-seconds 900)"
   ./seat_scenarios.sh --profile '<development-profile>' --region ca-central-1
   ./seat_scenarios.sh --profile '<development-profile>' --region ca-central-1
   ```

   Require both manifests to report `passed`, including final general availability
   **1** and premium availability **2**. Keep each generated evidence directory;
   refresh the token if it cannot remain valid for both runs.
2. Read the created ready Event using `events read` from either run's evidence.
   Use one of its saved account IDs for a fresh `TigerBeetle` Operation containing
   only `lookup_accounts`. Submit another fresh Operation with a new unused
   native account ID. Use authenticated [POST and query GET](#8-test-query-get-and-intake-post),
   fresh Operation UUIDs and the same `gosha` token. Require terminal `SUCCESS`
   for the known account and `FAILURE` for the absent account. For both UUIDs,
   require executor `published` and completion `finalized` records with the
   corresponding terminal Result type only on the completion record.
3. Submit a fresh `SeatReservation` Operation containing a malformed confirmation,
   for example `{"command":"confirm_seats","event_id":"<event-uuid>"}` (missing
   `reservation_id`). Require terminal `FAILURE` with `code: invalid_request`, a
   submission `rejected` record with its safe schema reason and rejection-publication
   stage, and a completion `finalized` record with `FAILURE`.
4. [Download all six Lambda logs](#9-download-lambda-logs), including query. Use the
   new records to correlate the five instrumented functions by Operation UUID,
   then SQS message ID and Lambda request ID per attempt. Query retains its
   existing logs. Confirm the seat flow traverses intake, seat submission, native
   executor and seat completion, and the lookup-only flow traverses intake,
   native executor and native completion. Investigate any ERROR, retry, or
   `started` record without a final summary before accepting the rollout.

## 9. Download Lambda logs

Run the stack-aware log helper with an explicit Lambda selection:

```sh
./lambda_logs.sh intake
./lambda_logs.sh query
./lambda_logs.sh authentication
./lambda_logs.sh tiger-beetle-processor
./lambda_logs.sh tiger-beetle-completion-processor
./lambda_logs.sh seat-reservation-processor
./lambda_logs.sh seat-reservation-completion-processor
```

The stack name is fixed as `aws-lambda-zig-demo`. The helper resolves the
selected function's name from `IntakeFunctionName`, `QueryFunctionName`,
`AuthenticationFunctionName`, `TigerBeetleProcessorName`,
`TigerBeetleCompletionProcessorName`, `SeatReservationProcessorName`, or
`SeatReservationCompletionProcessorName`. It writes a root-level file named
after the deployed function, such as `intake-lambda.log`. It uses the standard
`AWS_PROFILE` and `AWS_REGION` environment variables, defaulting to `dev` and
`ca-central-1`:

```sh
AWS_PROFILE=dev AWS_REGION=ca-central-1 ./lambda_logs.sh intake
```

Lambda creates `/aws/lambda/<function-name>` on first invocation. If the group
is missing, the helper reports it and exits successfully. The first download
from an existing group reads all retained events. Subsequent runs parse the
final event header, then query beginning with the following millisecond. Event
headers contain a UTC timestamp without a timezone suffix:

```text
2026-08-09T19:21:14.335 message
```

Embedded newlines remain as unprefixed continuation lines. The script stages
and validates the complete paginated AWS response before appending anything.
The local AWS identity needs `cloudformation:DescribeStacks` and
`logs:FilterLogEvents`; these are caller permissions and do not change the
Lambda execution role. Refresh an expired IAM Identity Center session with:

```sh
aws sso login --profile "${AWS_PROFILE:-dev}"
```

The derived root-level `.log` file is ignored by Git. Lambda logs can contain
private operational data, so do not publish or commit copied log files. Logs
created by earlier versions of the helper with `[event-id=...]` headers are
unsupported; remove or rename the existing log before running the updated
helper.

### Inspect API access logs

The API stage sends six fields to a separate stack-owned CloudWatch log group.
All values are JSON strings, including status and millisecond timings, so absent
integration data does not leave an unquoted value in the JSON format.

| Field | Meaning |
| --- | --- |
| `request_id` | Gateway request ID (`$context.requestId`) |
| `integration_request_id` | Integration endpoint request ID, when available (`$context.integration.requestId`) |
| `route_key` | Configured method and route template (`$context.routeKey`), such as `GET /operations/{id}` |
| `status` | HTTP response status (`$context.status`) |
| `response_latency_ms` | Total gateway response latency (`$context.responseLatency`) |
| `integration_latency_ms` | Integration latency, when available (`$context.integration.latency`) |

These are the [HTTP API access-log variables](https://docs.aws.amazon.com/apigateway/latest/developerguide/http-api-logging-variables.html).
The format excludes credentials, request/response bodies, query strings, client
IPs, raw caller paths, and additional identity or business fields. The configured
route template does not expose the caller's Operation UUID. For unmatched routes,
route metadata can be unavailable; the format does not fall back to the raw path.

Discover the generated group name from the selected stack, using the existing
profile and Region context. Run these read-only commands when inspecting a
deployed stack:

```sh
STACK_NAME="${STACK_NAME:-aws-lambda-zig-demo}"
ACCESS_LOG_GROUP="$(aws cloudformation describe-stack-resource \
  --stack-name "$STACK_NAME" \
  --logical-resource-id OperationsApiAccessLogGroup \
  --query 'StackResourceDetail.PhysicalResourceId' --output text \
  --profile "${AWS_PROFILE:-dev}" --region "${AWS_REGION:-ca-central-1}")"

aws logs tail "$ACCESS_LOG_GROUP" --since 1h --format short \
  --profile "${AWS_PROFILE:-dev}" --region "${AWS_REGION:-ca-central-1}"
```

The caller needs `cloudformation:DescribeStackResource` and log-reading permissions
(`logs:DescribeLogStreams` and `logs:FilterLogEvents` for this example).
Select that group and a time window in CloudWatch Logs Insights to inspect fields:

```text
fields @timestamp, request_id, integration_request_id, route_key, status,
       response_latency_ms, integration_latency_ms
| sort @timestamp desc
| limit 100
```

When `integration_request_id` is available for a Lambda invocation, use it to
look for the corresponding request in the routed Intake or Query function's
logs. Runtime START/END/REPORT lines contain the Lambda request ID; structured
Intake diagnostics also expose `lambda_request_id`. The gateway `request_id` is
a separate identifier. Pre-integration rejections such as throttling or unmatched
routes may have no integration ID or timing and no Lambda invocation. Treat
unavailable values as missing; no exact placeholder representation is guaranteed.
Service request IDs aid diagnosis and are not authorization evidence. These
diagnostics do not promise universal correlation or a complete audit ledger.

Records have seven-day retention. Normal stack cleanup deletes the access-log
group and delivery policy, including the group's remaining records. Existing
Lambda application-log configuration and retention are unchanged.
Local configuration and rendered-format tests establish declared behavior and
representative JSON validity. Actual AWS log delivery and retention behavior
require separately authorized cloud validation; local checks do not prove receipt.

### Investigate structured outcomes

Select the log groups for the five instrumented functions and the relevant time
window in CloudWatch Logs Insights. The new JSON lines have `schema_version: 1`;
seat ERROR diagnostics and runtime START/END/REPORT lines have separate shapes.
Inspect one Operation across all attempts:

```text
fields @timestamp, component, stage, outcome, level, lambda_request_id,
       sqs_message_id, sqs_sent_ms, sqs_first_received_ms,
       command, reason, failure_code, result_type, http_status
| filter schema_version = 1 and operation_id = "<operation-uuid>"
| sort @timestamp asc
```

For each SQS message, subtract `sqs_sent_ms` from `sqs_first_received_ms` to
estimate queue time before the first receive. Match `lambda_request_id` to the
Lambda `START` line in the same log group and subtract `sqs_first_received_ms`
from its timestamp in Unix milliseconds to estimate the delay before execution.
On redelivery the first receive timestamp still refers to the original receive,
so the second interval includes earlier attempts and time between deliveries.

Inspect failures and uncertain delivery separately from expected conditional
conflicts:

```text
fields @timestamp, @logStream, component, operation_id, sqs_message_id, lambda_request_id,
       stage, outcome, reason, service_operation, service_code, service_http_status,
       service_request_id, transport_error, transport_phase, transport_cause,
       transport_attempt, transport_elapsed_ms, transport_connection_reused,
       transport_connection_idle_ms, transport_connection_marked_closing,
       transport_effective_max_attempts, sdk_invocation_id, transport_result,
       transport_attempts, transport_failures, diagnostic_code
| filter schema_version = 1 and (level = "ERROR" or outcome in ["retry", "transport_outcome"])
| sort @timestamp asc
```

To investigate a hard timeout, filter the first query by the `lambda_request_id`
from a `started` record and inspect the runtime REPORT line in that same log
stream. No final summary is guaranteed after a process timeout or crash. A
`published` record proves SQS publication only; use the final processor and
an authenticated Operation query to establish the terminal Result. Native
completion's `acknowledged_conflict` leaves the saved Result unknown; seat
completion's `winner_observed` describes a validated durable winner. Service
records preserve safe code/status/request ID without including AWS error text.
For Seat Event listing, filter `stage = "events_query"` to compare transport
attempts with the final SQS retry summary using the Lambda request and SQS
message IDs. The attempt counter starts at one for each DynamoDB Query page
or SQS send.

To investigate a warm Seat Submission environment, include INFO records so
conditional conflicts and successful dispatches appear alongside failures.
Use this filter in place of the second query's filter.

```text
| filter schema_version = 1 and component = "seat_submission"
    and operation_id = "<operation-uuid>"
```

Match details to the final summary by `lambda_request_id` and `sqs_message_id`.
Follow the SQS message ID across redeliveries. Within each delivery, group
failed attempts and their `transport_outcome` by `sdk_invocation_id`.
For `create_event`, `DynamoDB.GetItem` at `event_read` can be the initial
lookup or a separate readback after `DynamoDB.PutItem` at `event_insert`.
A missing insert response can still lead to `dispatched` at `native_publish`
after a successful readback. Clean calls emit no transport details.
Compare `SQS.SendMessage` failures with the summary in the same `@logStream`.
A null `transport_connection_reused` means the SDK could not determine reuse.

For Seat Completion, filter on `component = "seat_completion"` to follow each
DynamoDB write and its separate winner read. A reused send with
`transport_connection_marked_closing = true` shows the SDK flagged the socket
for cleanup. Compare `transport_connection_idle_ms` across warm invocations.
For both seat handlers, verify that failed transport attempts report
`transport_effective_max_attempts = 1`.
Check the processor summary for the delivery decision after a failed call.

### Monitor Operations

Use a full SAM update with the current Lambda packages to replace the Seat
Reservation dashboard with the Operations dashboard. The update adds
`METRICS_STACK_NAME` to all seven Lambdas, enables `EventCount` on all five
SQS mappings, and sets `ORIGIN_TIMESTAMP_ATTRIBUTE` on TigerBeetle Execution
to the existing `seat_origin_sent_ms` attribute. Refresh saved dashboard links
using the new `OperationsDashboardName` output. Development code sync handles
later code-only updates.

A full SAM update with the current Lambda packages deploys the TigerBeetle
batch charts and the processor code that emits their samples.

The deployer needs permissions to manage the stack's CloudWatch dashboard,
Logs metric filters, and Lambda event source mappings. Custom metrics, log
ingestion, and dashboard usage are subject to
[CloudWatch pricing](https://aws.amazon.com/cloudwatch/pricing/).

Use the stack output to find the dashboard under **CloudWatch → Dashboards**.
The default name is `aws-lambda-zig-demo-operations-ca-central-1`. The name
includes the Region because dashboard names are account-wide.

```sh
aws cloudformation describe-stacks \
  --stack-name "${STACK_NAME:-aws-lambda-zig-demo}" \
  --query 'Stacks[0].Outputs[?OutputKey==`OperationsDashboardName`].OutputValue | [0]' \
  --output text --profile "${AWS_PROFILE:-dev}" --region "${AWS_REGION:-ca-central-1}"
```

Start with Lambda invocations, errors, throttles, and p95 duration. Compare
queue age and depth with event source mapping failures and final SQS record
outcomes. A Lambda can report partial-batch retries while its invocation error
count stays at zero. The queue age, depth, and mapping failure charts show
separate series for the account lookup queue and the general execution queue.
The API access-log charts count route-level responses,
including throttles and errors returned by API Gateway before invoking a function.

Application metrics use the `AwsLambdaZigDemo/Operations` namespace with
`StackName` and `Component` dimensions. HTTP response classes, cache outcomes,
Intake fault stages, and SQS record outcomes use bounded dimensions. Query counts
cache hits and misses before tenant filtering. Authentication counts invocations
that exhaust the handler's time budget. TigerBeetle Execution measures native
duration once per batch that reaches native execution, including failed native
work, and counts native-phase record retries.

Two TigerBeetle Execution charts show average and maximum batch sizes over
one-minute periods. `SqsBatchMessages` measures all messages per SQS delivery,
including deferred records. `NativeBatchEvents` measures events per Native Request and
shows each command family. Use `SampleCount` for the number of observed batches
and `Sum` for the total messages or events across those samples. These measures
include redeliveries or native attempts that fail. See the
[batch metrics contract](TIGER_BEETLE_PROCESSOR.md#batch-metrics).

The Seat Reservation section retains the business series under
`AwsLambdaZigDemo/SeatReservation`. Compare publishes and newly observed
durable Results as trends. Republished messages add publish samples, and
readback after an uncertain write can observe a Result without adding a sample.
First-queue-to-durable-Result latency starts at SQS enqueue and ends at the
observed new write. Check its sample count and missing-timing count before
interpreting percentiles. See the [Seat Reservation processing metrics](SEAT_RESERVATION.md#processing-metrics).

| What you see | Where to look next |
| --- | --- |
| Queue age and visible depth rise | Check the affected Lambda's errors and throttles, event source mapping failures, and SQS record retries. |
| Results fall while retries or invalid acknowledgments rise | Open the affected Lambda logs. For structured processing records, filter `schema_version = 1` by `stage`, `reason`, or `operation_id`. |
| `insufficient_seats` rises with steady latency and queue drain | Check demand and available capacity. For `reservation_expired` or `outside_sale_window`, compare queue and completion delays with the hold duration and Seat Sale Window. |
| Native p95 or native-phase retries rise | Check the shared TigerBeetle queue and execution logs. With WireGuard enabled, check the EC2 status widget and [gateway diagnostics](#diagnose-failures). |
| DynamoDB throttles rise | Identify the Operations, Pending Sign-ins, Seat Events, or selected Ledger Counter table. Use handler logs to attribute effects on shared tables. |
| Submit or poll 429s or 5xx responses rise | Compare API access logs with Intake and Query HTTP metrics. For submissions, check the persistence and publish fault series. |

For acceptance in an authorized test stack, exercise the
[Seat Reservation scenarios](#seat-workflow-evidence-and-deployed-scenarios)
and representative Query, Authentication, and TigerBeetle workloads. Verify
that the dashboard shows activity in the correct component and that the
business section distinguishes stalled processing from capacity rejection.
Verify that SQS delivery sizes match the active mappings in
[`template.yaml`](../template.yaml) and the native chart shows samples for each
command family exercised.
Use observed reserve and confirm latency, the configured hold duration, and
the sale deadline to establish separate latency targets.

## 10. Create, read, update, and delete persisted Operations

`persistence.sh` is the supported local persistence command. It defaults to
profile `dev`, region `ca-central-1`, and stack `aws-lambda-zig-demo`. It
exports the selected profile's temporary credentials, resolves the
`OperationsTable` physical resource, and runs the requested operation. Override
the defaults with `PROFILE`, `REGION`, or `STACK_NAME`.

To permanently delete every Operation from the resolved table, run:

```sh
./persistence.sh delete-all
```

`delete-all` does not require the local Zig command implementation to be built.
It scans and counts the table, requires typing `delete`, deletes every item,
and verifies that the table is empty. It also requires `jq` locally.

Create an Operation from its unchanged input JSON view while supplying required
tenant metadata separately. A tenant must be valid UTF-8 between 1 and 64
bytes:

```sh
operation_json='{"id":"00112233-4455-6677-8899-aabbccddeeff",'\
'"name":"echo","body":{"message":"hello","count":2}}'
printf '%s\n' "$operation_json" \
  | ./persistence.sh create --tenant 'tenant-a'
```

Retry create with the original UUID, tenant, name, and body. When the UUID already
identifies an Operation with the same Operation hash, create returns the current
stored Operation, including its state, `last_updated`, `expires_at`, and completed
result when present. A different hash, including one derived under another
tenant, returns `dynamodb: operation conflict` with exit code `1`.

Read the persistent output view:

```sh
./persistence.sh read \
  --id 00112233-4455-6677-8899-aabbccddeeff
```

`SUBMITTED` requires empty standard input. `COMPLETED` requires the full tagged
result envelope on standard input. Both the input and compact envelope,
including `type` and `payload`, must be no larger than 98,304 bytes (96 KiB):

```sh
./persistence.sh update \
  --id 00112233-4455-6677-8899-aabbccddeeff \
  --state SUBMITTED \
  </dev/null

printf '%s\n' \
  '{"type":"SUCCESS","payload":{"transfer_id":"00112233-4455-6677-8899-aabbccddeeff"}}' \
  | ./persistence.sh update \
      --id 00112233-4455-6677-8899-aabbccddeeff \
      --state COMPLETED
```

Each successful update refreshes both `last_updated` and `expires_at`, keeping
the expiry exactly 24 hours after the update timestamp.

Lifecycle ordering is monotonic: `SUBMITTED` may refresh or transition once to
`COMPLETED`. Completed Operations cannot reopen, change outcome, or refresh
with the same outcome. Exit code `1` means the item
was missing or a create/update conflict occurred. Both conflict paths emit
`dynamodb: operation conflict`. Exit code `2` means invocation, validation,
configuration, AWS, or internal failure.

The caller running `persistence.sh` needs `dynamodb:GetItem`,
`dynamodb:PutItem`, and `dynamodb:UpdateItem` permissions for the table, plus
`cloudformation:DescribeStackResource` to resolve the table resource. Its `delete-all`
command additionally needs `dynamodb:Scan` and `dynamodb:DeleteItem`. The
Lambda roles do not grant these permissions to the local AWS identity;
TigerBeetle processor itself has no DynamoDB permissions.

### Seat Event metadata utility

The host `events` utility reads and inserts Event metadata in `SeatEventsTable`.
The `events.sh` wrapper submits Seat Reservation Operations for creation, Event
details and listing, reservations, confirmations, and availability. Its `read`
command reads metadata from DynamoDB. SAM provisions the table without TTL
independently of Operations.

The table requires separate String keys `tenant` (partition) and `event_id`
(sort), without TTL. The direct binary uses the pinned SDK's standard AWS
credentials, profile, Region and endpoint configuration. Authenticate the
selected identity before table commands; it needs table-scoped `dynamodb:PutItem`
and `dynamodb:GetItem`. Wrapper execution needs AWS CLI credential export.
Processor commands need a valid `PASETO_TOKEN` and, when `--api-url` is omitted,
`cloudformation:DescribeStacks` to discover `OperationsApiUrl`. Direct wrapper reads need
`cloudformation:DescribeStackResource` and `dynamodb:GetItem`. These are operator
permissions; this utility adds no Lambda IAM or SAM resources.

Build the host binary independently and inspect credential-free help:

```sh
zig build build-events
zig-out/bin/events --help
./events.sh --help
```

The direct binary's `events create` inserts validated `creating` metadata
absent-only; `events read` uses a strongly consistent tenant/Event key.
Both commands require `--tenant` and `--event-id`. Creation accepts one complete
logical Event document on stdin,
whose tenant and event ID must match those arguments. See the
[Seat Reservation reference](SEAT_RESERVATION.md) for exact fields and validation.
The utility stores supplied ledger/account IDs. It does not allocate a ledger,
create or fund native resources, implement a public creation Operation, or
finalize readiness. It has no replace, update, reset, or delete-all command.

For direct execution, select the intended existing table and authenticated
profile explicitly. These example IDs describe metadata only; operators supply
identities appropriate to their cluster.

```sh
export EVENTS_TABLE_NAME='<events-table-name>' AWS_PROFILE=dev AWS_REGION=ca-central-1

cat <<'JSON' | zig-out/bin/events create \
  --tenant tenant-a --event-id 00000000-0000-0000-0000-000000000001
{"tenant":"tenant-a","event_id":"00000000-0000-0000-0000-000000000001","ledger":1001,"timeout_seconds":300,"description":"Matinée","created_at":1785542400,"sale_starts_at":1788220800,"sale_ends_at":1796083200,"capacity_account_id":"1","allocation_account_id":"2","state":"creating","classes":{"general":{"total":100,"tb_account_id":"3"}}}
JSON

zig-out/bin/events read \
  --tenant tenant-a --event-id 00000000-0000-0000-0000-000000000001
```

A racing or uncertain insertion returns the validated saved winner, including
its IDs, ledger, creation time and current state. Different classes, timeout,
description or sale window
report a conflict. If readback cannot establish a saved winner, creation fails
and the caller retries with the same tenant/Event identity.

The wrapper uses the same AWS selection as `seat_scenarios.sh`. Command-line
`--profile`, `--region`, and `--stack-name` options before the command override
the environment. Profile selection uses `AWS_PROFILE`, `AWS_DEFAULT_PROFILE`,
then `PROFILE`, otherwise the AWS CLI default credential chain. Region selection
uses `AWS_REGION`, `AWS_DEFAULT_REGION`, then `REGION`, otherwise `ca-central-1`.
`STACK_NAME` defaults to `aws-lambda-zig-demo`. An inherited profile preserves
environment credentials; explicit `--profile` selects that profile through the
AWS CLI. The wrapper exports resolved credentials using
`aws configure export-credentials --format process`, supports credentials with
or without a session token, and disables EC2 metadata discovery.

For HTTP commands, `--api-url https://api.example.com` before the command selects
an existing custom-domain HTTPS origin instead of discovering `OperationsApiUrl`.
The option applies to all processor commands and their Operation polling.
The origin accepts an optional trailing slash
and no credentials, path prefix, query string, or fragment. It must already map
to the selected stack's API and stage at the root. AWS credential/profile handling
is unchanged; the wrapper does not configure DNS, certificates, or API mappings.
The `read` command accesses DynamoDB directly and rejects `--api-url`.

```sh
./events.sh --profile dev --region ca-central-1 --api-url https://api.example.com \
  check_seats --event-id 00000000-0000-0000-0000-000000000001
```

If credential export fails for a profile configured with `sso_session` or legacy
`sso_start_url`, the wrapper runs
[`aws sso login`](https://docs.aws.amazon.com/cli/latest/reference/sso/login.html)
once using the same profile selection, then retries export once. Login can open
the browser and require you to complete sign-in. Login instructions and progress
go to stderr; stdout retains the command's JSON output. All wrapper commands
use this recovery. Non-SSO export failures, failed login and a failed retry exit
`2` before resource discovery or Operation submission.

Wrapper creation takes required, repeatable `--class TAG=COUNT` arguments instead
of stdin JSON. There are no default seat classes or counts. It accepts 1–31
distinct classes with positive u32 counts; tags follow the
[public command contract](SEAT_RESERVATION.md#commands). `--timeout-seconds`
defaults to 300 and accepts a positive u32 reservation timeout. Pass a description
with `--description` and whole UTC Unix seconds with `--sale-starts-at` and
`--sale-ends-at`. The processor records `created_at`. `PASETO_TOKEN`
authenticates a `SeatReservation` Operation containing `create_event` at the
stack's `OperationsApiUrl` at `POST /operations`; the handler verifies the tenant,
and processors allocate the ledger and native IDs. No host binary is required for creation.

With AWS credentials and `PASETO_TOKEN` already exported:

```sh
sale_start="$(date +%s)"
sale_end=$((sale_start + 86400))

./events.sh create --class general=100 --class premium=25 --timeout-seconds 600 \
  --description 'Matinée' --sale-starts-at "$sale_start" --sale-ends-at "$sale_end"

# Select an Operation/Event UUID explicitly, including when retrying an uncertain POST.
./events.sh create --class general=100 --class premium=25 --timeout-seconds 600 \
  --description 'Matinée' --sale-starts-at "$sale_start" --sale-ends-at "$sale_end" \
  --event-id 00000000-0000-0000-0000-000000000001
```

Creation generates a fresh Operation/Event UUID unless `--event-id` is supplied.
It prints the intake Operation JSON and does not wait for initialization.
`SUBMITTED` does not establish readiness; use the authenticated
[query GET](#8-test-query-get-and-intake-post) with the returned ID to observe
completion. Retry uncertain requests with the same UUID and creation fields.
For administrative metadata insertion with supplied ledger/account IDs, invoke
`zig-out/bin/events create` directly with the JSON document shown above.

Wrapper `get_event` requires `--event-id UUID` and returns
[public Event details](SEAT_RESERVATION.md#event-details-workflow). Wrapper
`get_events` takes no command options and returns the
[tenant's Event list](SEAT_RESERVATION.md#event-listing-workflow) in descending
ledger order, with up to 100 entries and no client pagination. Both use the
tenant from `PASETO_TOKEN`. The list requires a token without Processor Grants.
With AWS credentials and `PASETO_TOKEN` already exported:

```sh
./events.sh get_event --event-id 00000000-0000-0000-0000-000000000001
./events.sh get_events
```

Wrapper availability checks require `--event-id` and accept the shared profile,
Region and stack selectors. `PASETO_TOKEN` supplies the tenant; `--tenant` is
ignored if supplied. With AWS credentials and `PASETO_TOKEN` already exported:

```sh
./events.sh check_seats --event-id 00000000-0000-0000-0000-000000000001

./events.sh --profile dev --region ca-central-1 --stack-name '<stack-name>' check_seats \
  --event-id 00000000-0000-0000-0000-000000000001
```

Availability checks submit a `SeatReservation` Operation whose Body contains
exactly `command: "check_seats"` and `event_id`.

Wrapper reservations require `--event-id`, one scalar `--class TAG` and
`--quantity COUNT`. The Event ID is a canonical UUID, the class follows the
[public tag rules](SEAT_RESERVATION.md#commands), and quantity is a positive u32
integer (1–4,294,967,295). Missing, duplicate or incompatible options are rejected
before AWS or HTTP calls. The shared profile, Region and stack selectors apply.
With AWS credentials and `PASETO_TOKEN` already exported:

```sh
./events.sh reserve_seat --event-id 00000000-0000-0000-0000-000000000001 \
  --class general --quantity 2

./events.sh --profile dev --region ca-central-1 --stack-name '<stack-name>' reserve_seat \
  --event-id=00000000-0000-0000-0000-000000000001 --class=general --quantity=2
```

The reservation Body contains exactly `command: "reserve_seats"`, `event_id`,
`class` and numeric `quantity`. `PASETO_TOKEN` supplies the tenant; `--tenant`
overrides are rejected. This command creates a timed hold without confirmation.
The Event must be ready and owned by the authenticated tenant. A successful
Result contains `event_id`, `class`, `quantity` and a reservation UUID in
`reservation_id`. A failure contains `code`, such as `insufficient_seats`. The
[reservation workflow](SEAT_RESERVATION.md#reservation-workflow) defines hold
lifetime and retry semantics; success does not promise remaining hold lifetime.

Wrapper confirmations require `--event-id UUID` and `--reservation-id UUID`.
Use the lowercase, hyphenated `reservation_id` from a successful reservation
Result. The pending transfer identifies its Seat Class. The wrapper rejects
all-zero and all-f reservation UUIDs and missing, duplicate or incompatible
options before AWS or HTTP calls. The shared profile, Region and stack selectors apply.
With AWS credentials and `PASETO_TOKEN` already exported:

```sh
./events.sh confirm_seats --event-id 00000000-0000-0000-0000-000000000001 \
  --reservation-id '<reservation_id>'

./events.sh --profile dev --region ca-central-1 --stack-name '<stack-name>' confirm_seats \
  --event-id=00000000-0000-0000-0000-000000000001 --reservation-id='<reservation_id>'
```

The confirmation Body contains exactly `command: "confirm_seats"`, `event_id`
and UUID `reservation_id`, copied from `--reservation-id`. `PASETO_TOKEN` supplies the
tenant. The wrapper rejects `--tenant` overrides.
Confirmation posts the full held quantity for any Seat Class of the owned, ready Event.
A successful Result contains exactly `event_id` and `confirmation_id`, the UUID of
the posting transfer submitted by the confirmation attempt.
A failure contains `code`, such as
`reservation_expired` or `invalid_reservation`.
The [confirmation workflow](SEAT_RESERVATION.md#confirmation-workflow) defines
repeat-confirmation and failure semantics.

When upgrading from class-bearing confirmation requests, stop producers and drain
the old requests and native completions from queued, delayed and in-flight messages,
including retained dead-letter messages eligible for replay. Upgrade both seat
processors together and update callers before resuming submissions. The new request
and Context decoders reject `class`; they do not accept both schemas. Existing Event
metadata and pending reservations need no migration, and previously completed
Operations keep their original Results, including any saved `class` field.

Each Event details request, list, check, reservation or confirmation generates
a fresh Operation UUID independently of any Event UUID. The handler derives the tenant from the verified
token. The wrapper takes that tenant from the authenticated intake response and
verifies it on subsequent query responses, without decoding token
claims or sending a tenant override in the public Body. No host binary is
required. The wrapper validates the selected HTTPS origin and constructs both
routes from it before submission.

After submission, the wrapper immediately queries the new Operation and waits
one second between subsequent reads while its state is `SUBMITTED`. It has no
overall polling limit. Each query prints its Operation JSON on one line, including
`SUBMITTED` observations. The final line contains the completed Operation and its
`result`; the command exits `0` for either a `SUCCESS` or `FAILURE` Result. Successful
availability Results contain `total` and `available` for every Seat Class; see the
[availability workflow](SEAT_RESERVATION.md#availability-workflow) for observation
semantics. HTTP, transport and malformed or mismatched Operation responses stop
the command with exit `2`; diagnostics include the Operation UUID after an HTTP
attempt so callers can use the [query GET](#8-test-query-get-and-intake-post) to
inspect an uncertain request. The wrapper does not automatically resubmit uncertain
requests. Running `reserve_seat` again creates a new Operation and may reserve
additional seats; inspect the reported Operation UUID before deciding to repeat it.

`./events.sh read` returns persisted Event metadata directly from DynamoDB.
It requires explicit `--tenant` and `--event-id` arguments. The tenant
contains 1–64 UTF-8 bytes. Reads use AWS IAM for metadata access and do not parse
or require `PASETO_TOKEN`. They resolve the `SeatEventsTable` logical resource
through CloudFormation's `describe-stack-resource`, export `EVENTS_TABLE_NAME`,
and run the host binary. Help also works as
`create --help`, `read --help`, `check_seats --help`, `reserve_seat --help` or
`confirm_seats --help`, without AWS commands, credentials, resource discovery, or
a built binary.

```sh
# Use the existing AWS environment; no token is required:
./events.sh read --tenant tenant-a --event-id 00000000-0000-0000-0000-000000000001

# Select the AWS profile, Region, and stack explicitly:
./events.sh --profile dev --region ca-central-1 --stack-name '<stack-name>' read \
  --tenant tenant-a --event-id 00000000-0000-0000-0000-000000000001
```

Direct-binary creation stdin is bounded at 16 KiB; commands accept at most six
arguments, each at most 4,096 bytes, with tenant limited to 64 bytes. Logical
metadata must fit 16 KiB and the SDK's typed-item encoding must fit 32 KiB.
Success prints one complete JSON Event plus a newline. Direct-binary exit `1`
means an unavailable Event or a configuration conflict; exit `2` means invalid
input/configuration, malformed storage, service failure, unresolved insertion,
or output failure. Binary and
wrapper diagnostics omit credentials and service response bodies. Wrapper
errors exit `2`; creation failures include the Operation UUID so an uncertain
request can be retried with the same identity.

Run local deterministic utility checks with:

```sh
zig build test-seat-reservation test-seat-persistence test-events-cli
bash tests/events_wrapper_test.sh
```

These tests are part of the ordinary `zig build test` graph and contact no AWS
service. Wrapper tests mock AWS, intake/query HTTP calls and polling delays. They
do not certify deployed permissions, resource resolution or native provisioning.
No Lambda ZIP is required for the host utility.

### Backfill Seat Event sale metadata

Use a maintenance window to backfill older Event items before switching readers.
Pause Seat Reservation submissions and direct Event writes. Let in-flight seat
work finish, including native work on the shared TigerBeetle queue and seat
completion messages. Keep traffic paused through the backfill and code switch.

Select the physical `SeatEventsTable` for the target stack using its
`SeatEventsTableName` output. The script uses the selected AWS CLI profile and
Region and requires `dynamodb:Scan` on that table. Applying the backfill also
requires `dynamodb:UpdateItem`.

```sh
export AWS_PROFILE=dev AWS_REGION=ca-central-1
events_table='<physical-events-table-name>'

./scripts/backfill_seat_event_metadata.sh --table-name "$events_table"
./scripts/backfill_seat_event_metadata.sh --table-name "$events_table" --apply
./scripts/backfill_seat_event_metadata.sh --table-name "$events_table"
```

The first call counts items with missing values. `--apply` fills just the missing
attributes. It uses `Event ID <ledger>` for the description and midnight UTC on
August 1, September 1, and December 1, 2026 for creation, sale start, and sale
end, respectively. Rerun `--apply` after a failed or interrupted run. The final
dry run should report `Seat Events needing backfill: 0`.

Switch both seat processors and the Event tools and creation clients before
resuming traffic. Readers require all four attributes, so keep the maintenance
window open if any legacy rows remain. For a 300-second reservation timeout,
backfilled Events stop taking reservations at 23:55 UTC on November 30 and stop
taking confirmations at 00:00 UTC on December 1. Both checks use seat submission
processing time.

### Local seat processor compilation

Compile the seat handlers for the host without cloud resources:

```sh
zig build build-seat-processors
zig build test-seat-processors
```

The [seat reference](SEAT_RESERVATION.md#rejection-workflow) describes runtime
configuration and current behavior. These host builds create no Lambda ZIPs;
the full ARM64 build separately installs both seat Lambda bootstraps, and SAM
provisions their queues and mappings. Host compilation does not establish live IAM,
trigger delivery or connectivity. The composed processor tests exercise confirmation
submission and completion with mocked DynamoDB and queue effects, including
class-free Results, native failure mapping and retired-request rejection. They are
also part of `zig build test`.

Run the separate runtime suite to exercise all seven handlers, including
both seat processors, through the real Lambda event loop:

```sh
zig build test-runtime --system zig-pkg --summary all
```

This suite requires permission to bind a fake Runtime API to `127.0.0.1` on an
operating-system-assigned port. It uses mocked external effects and needs no AWS
credentials or live TigerBeetle replica. The six seat cases cover warm ready-Event
caches, publication and persistence retries, and malformed-SQS recovery. The
existing `test-seat-processors` command remains socket-free. See the
[runtime check guide](agents/local-checks.md#runtime-integration-checks) for the
full coverage and environment requirements.

### Global ledger counter utility

The host `ledger-counter` utility discovers the selected stack's actual owned
or referenced table through `LedgerCounterTableName`, and its configured record
through `LedgerCounterId`. The direct binary also accepts explicit table
configuration. Full `deploy.sh` verifies selected setup through the shared read
contract; it never initializes or allocates counter state. Run
[explicit first-time setup](#durable-data-guards-and-first-time-counter-setup)
for the intended new binding before seat creation. Development sync performs
no counter setup or inspection.

The shared [global allocator contract](SEAT_RESERVATION.md#global-ledger-allocator)
supports independent records with String partition key `counter_id` and Number
u32 `high_water`. The table has no sort key or TTL. The actual physical table and
selected ID define the binding. Participating deployments and tenants requiring
one sequence use the same binding independently of native cluster selection;
different bindings may allocate equal numeric values. ID selection does not
change the key schema or rewrite existing `"global"` records. A deployment may own this table or explicitly reference an
existing one; only the owner may clean it up. These utilities create no table
and expose no deletion, reset, decrement, recycling or repair command. Deleting
an owned table removes all its counters; referenced tables and their counters
remain the owner's responsibility.

The direct binary uses the pinned SDK's standard credentials, profile, Region
and endpoint configuration. Authenticate the selected identity before table
commands. Operator permissions are table-scoped `dynamodb:GetItem` for read,
plus `dynamodb:PutItem` for init and `dynamodb:UpdateItem` for allocate. Wrapper
execution also needs AWS CLI credential export and
`cloudformation:DescribeStacks`. These utilities add no Lambda IAM permissions
or SAM resources, and generate no Lambda ZIP packages.

Build the host binary and inspect credential-free help:

```sh
zig build build-ledger-counter
zig-out/bin/ledger-counter --help
./ledger-counter.sh --help
```

The binary selects `--counter-id <id>` before the command, then
`LEDGER_COUNTER_ID`, then `"global"`. IDs contain 1–128 ASCII bytes: letter or
digit first, then letters, digits, `.`, `_`, or `-`. Equality is case-sensitive
without trimming or normalization. Empty/invalid selections, missing option
values, duplicate selectors and unexpected arguments fail before effects.

For direct execution against the intended existing allocator, configure the
table and authenticated profile explicitly. Omitted ID selection retains the
existing default invocation:

```sh
export LEDGER_COUNTER_TABLE_NAME='<counter-table-name>' AWS_PROFILE=dev AWS_REGION=ca-central-1
zig-out/bin/ledger-counter read
```

Run `init` only for explicit first-time setup of a new selected counter. It
inserts 1000 absent-only, preserves that ID's existing record and prints its
validated current value. It leaves other IDs untouched. An interrupted setup may be rerun explicitly. A missing established
counter requires investigation; it is not authorization to initialize a new sequence. Native
cluster changes never justify setup, reset or rebinding to another table or ID.
Retain both components of an established binding; another initialized ID does
not establish sequence continuity.

```sh
# Explicit first-time setup only, after selecting the intended new global binding.
zig-out/bin/ledger-counter init
zig-out/bin/ledger-counter read
zig-out/bin/ledger-counter allocate
```

Select an independent new counter explicitly in the same existing table:

```sh
zig-out/bin/ledger-counter --counter-id demo-blue init
zig-out/bin/ledger-counter --counter-id demo-blue allocate
export LEDGER_COUNTER_ID=demo-blue
zig-out/bin/ledger-counter read
# Explicit selection overrides the environment and reads the original record.
zig-out/bin/ledger-counter --counter-id global read
unset LEDGER_COUNTER_ID
```

This setup does not alter the original `"global"` high-water value. Each new ID
starts at 1000 and allocates 1001 first; identical numbers across IDs are expected.
The configured shared client owns its table and ID text; request builders copy
both through SDK serialization/calls. Seat-runtime and SAM ID wiring remain
separate work and add no public SeatReservation fields.

`allocate` performs the same bounded conditional atomic increment exposed to
runtime callers. First allocation returns 1001; 4,294,967,295 is the last value.
Manual allocation consumes a value even if no Event uses it. Lost responses and
losing Event-creation races can leave permanent gaps. Never infer an uncertain
allocation from a later `read`: it cannot identify which caller consumed a value.
A fresh allocation may consume another value; no value is reclaimed.

Only use stack-wrapper execution when the selected stack exposes a valid
`LedgerCounterTableName` output. The wrapper defaults to `PROFILE=dev`,
`REGION=ca-central-1`, and `STACK_NAME=aws-lambda-zig-demo`, with `--profile`,
`--region`, and `--stack-name`
overrides before the command. It exports the selected profile's temporary
credentials, disables EC2 metadata discovery and resolves the selected stack's
`LedgerCounterTableName` output through `cloudformation describe-stacks`. This
output names the actual owned or referenced physical allocator table; the wrapper
never assumes a stack-owned logical resource and never discovers or requires a
native cluster ID. It exports `LEDGER_COUNTER_TABLE_NAME`, replacing any stale
environment table binding. ID precedence is explicit `--counter-id`, caller
`LEDGER_COUNTER_ID`, optional selected-stack `LedgerCounterId` output, then
`"global"`. Caller selections are validated before AWS commands. If no caller
selection exists, the wrapper queries the optional output and its presence:
a missing output defaults to `"global"`; an empty or invalid supplied output
fails. The literal ID `None` remains a valid selection. Existing stacks need
only `LedgerCounterTableName`. The wrapper
exports the effective `LEDGER_COUNTER_ID` and forwards explicit selection to
the prebuilt binary. It creates no counter state during discovery. Help
also works as `init --help`, `read --help`, and `allocate --help` without AWS
commands, credentials, discovery or a built binary.

Missing or invalid discovery fails with a fixed diagnostic naming the required
`LedgerCounterTableName` output; upstream data is omitted. Wrapper discovery is
mock-tested; template validation and mocks do not establish live IAM or connectivity.

```sh
./ledger-counter.sh --profile dev --region ca-central-1 --stack-name '<stack-name>' read
./ledger-counter.sh --stack-name '<stack-name>' --counter-id demo-blue read
```

Commands consume no stdin and accept at most five binary arguments (including
the executable name), each at most 256 bytes. SDK response bodies are capped at
8 KiB, with one HTTP attempt
per call. Allocation retries at most four definite concurrent conditional
rejections; it never retries a possibly successful mutation internally.
Success prints one bounded JSON object and newline, for example
`{"counter_id":"global","high_water":1001}`. For successful `allocate`, that
returned high-water value is the allocated ledger. Help prints usage text.
Exit `1` means missing state or exhaustion; exit `2` means invalid invocation or
configuration, corruption, contention, service failure, uncertain setup/allocation
or output failure. Fixed stderr messages omit arguments, credentials, table names
and upstream service details. Output failure after mutation may also consume a gap.

Run the credential-free deterministic checks:

```sh
zig build build-ledger-counter test-ledger-counter test-ledger-counter-cli
bash -n ledger-counter.sh
```

These suites also run in `zig build test`. They exercise real typed request
builders/serialization with controlled external effects, interleaved global
and independent selected-ID allocation, bounds, corrupt/missing state, wrong
returned keys, response uncertainty, table/ID ownership and explicit/configured
selection. They do not establish live DynamoDB, AWS IAM,
seat processor integration or cloud deployment behavior.

### Troubleshoot persistence command configuration

`dynamodb: missing or invalid configuration` is emitted before Operation JSON
is parsed when the local command implementation cannot load its AWS settings.
`persistence.sh` supplies the resolved table name, temporary credentials, and
region. Confirm `PROFILE`, `REGION`, and `STACK_NAME`; profiles backed by IAM
Identity Center may need a refreshed session:

```sh
aws sso login --profile "${PROFILE:-dev}"
```

Changing the piped Operation JSON cannot fix this diagnostic. Credential-export
or stack-resource lookup failures are reported directly by `persistence.sh`;
DynamoDB failures after configuration loading instead report
`dynamodb: AWS request failed`.

### Troubleshoot Lambda initialization

The SAM template supplies the intake Lambda with `OPERATIONS_TABLE_NAME`, the
`TigerBeetleQueue` route mapping, and their scoped IAM policies together. A
missing or invalid DynamoDB table name makes the intake bootstrap exit during
Lambda INIT, before it requests an invocation. Check the deployed template and
function configuration; no HTTP response can be produced for an INIT failure.
The route mapping is request-specific: the exact operation name `Completion`
is reserved and returns HTTP 400 before route lookup. A missing, empty, or
oversized `<operation.name>Queue` value also returns HTTP 400 before DynamoDB
persistence or SQS send. Route names are exact and case-sensitive.

A syntactically valid but nonexistent table, or missing `PutItem` permission,
does not fail INIT because startup makes no DynamoDB request. The first valid,
authenticated POST returns a sanitized HTTP 500 in those cases; inspect Lambda
logs and the SAM-managed stack resources without recording live table names or
account-specific identifiers in this repository. Likewise, a syntactically
valid but nonexistent queue or missing `SendMessage` permission is discovered
only after POST persists the `SUBMITTED` Operation and attempts submission. It
returns a sanitized HTTP 503, leaving the row available for a matching retry.

The query Lambda requires only `OPERATIONS_TABLE_NAME`; it has no queue
configuration. A missing or invalid table-name setting exits during query INIT.
A nonexistent table, missing `GetItem` permission, or DynamoDB service failure
is discovered by the first authenticated `GET /operations/{id}` and returns a sanitized
HTTP 503. A malformed stored item returns a sanitized HTTP 500.

The TigerBeetle processor requires `COMPLETION_QUEUE_URL`,
`TIGERBEETLE_CLUSTER_ID`, and `TIGERBEETLE_ADDRESSES`. Missing or invalid
settings exit during TigerBeetle processor INIT. A syntactically valid but nonexistent
Completion queue, missing `SendMessage` permission or SQS service failure surfaces
during batch publication. Check the `SQS.SendMessageBatch` summary for accepted
entries, failure codes and sender faults. An uncertain response retries the whole
request. Failed entries and uncertain requests also stop later publication.

The Completion processor requires only `OPERATIONS_TABLE_NAME`. A missing or
invalid table-name setting exits during Completion processor INIT. A nonexistent table,
missing `UpdateItem` permission, or DynamoDB service failure is discovered
while processing a Completion message. Completion logs the failure and requests a retry for the invocation's single SQS message.

## 11. Send, receive, and check queued Operations

`queue.sh` is the supported local queue command. It defaults to profile `dev`,
region `ca-central-1`, and stack `aws-lambda-zig-demo`. It exports the selected
profile's temporary credentials and requires a queue SAM logical resource ID as
its first argument. It resolves that resource's physical queue URL, exports the
URL under the same logical ID used by the CLI, and runs the requested operation.
Use `TigerBeetleQueue` for general execution, `TigerBeetleAccountLookupQueue`
to inspect the dedicated seat lookup queue, or `TigerBeetleCompletionQueue` for Completion.
Override the environment defaults with `PROFILE`, `REGION`, or `STACK_NAME`.

Send an internal Processor Message with explicit trusted tenant, Context, and Processor Grants:

```sh
message_json='{"operation_id":"00112233-4455-6677-8899-aabbccddeeff",'\
'"tenant":"demo-tenant","context":null,"processor_grants":null,"body":{"lookup_accounts":[{"id":"101"}]}}'
printf '%s\n' "$message_json" | ./queue.sh TigerBeetleQueue send
```

`send` validates and compactly serializes `src/processor_message.zig`'s envelope. `body` may be
up to 98,304 compact JSON bytes; `context` is required and permits up to 4,096 compact JSON
bytes, with null meaning no Context. `processor_grants` is required and accepts null or any JSON
value up to 512 compact bytes. `tenant` is required and permits 1–64 decoded UTF-8 bytes.
An optional nonempty `result_queue` permits 2,048 decoded bytes. The envelope permits 115,328 bytes. The command
rejects `--tenant` and full Operation snapshots. After a successful send, stdout contains the
exact message plus a newline. It never reads or updates DynamoDB. Use authenticated intake to
create the Operation and enqueue it together. To target `TigerBeetleCompletionQueue`,
supply a native result body for an existing submitted Operation.

Request every queue attribute and print one JSON object. Unknown future keys
are retained:

```sh
./queue.sh TigerBeetleQueue check
```

Consume queued messages until interrupted:

```sh
./queue.sh TigerBeetleQueue receive
```

On a deployed stack, this local consumer competes with the selected queue's
enabled Lambda event source mapping. Both execution queues feed TigerBeetle processor and
`TigerBeetleCompletionQueue` feeds the Completion processor. Use `receive` only when intentionally
taking messages away from that handler.

This is a destructive long-running consumer. It requests one message at a time
with `WaitTimeSeconds` set to `20` and silently polls again when SQS returns no
messages. For each message, it writes the body byte-for-byte, appends exactly
one newline, flushes stdout, and only then calls `DeleteMessage` with the
receipt handle. Bodies need not be JSON or canonical Operations and may contain
embedded newlines.

The consumer keeps the default SIGINT action. Ctrl-C terminates it promptly and
the shell reports status `130`. Interruption can occur after a message is
flushed but before deletion completes, so an already-printed message may become
visible and be printed again. A response missing the body or receipt handle is
rejected without deletion. AWS, malformed-response, output, deletion, and
internal failures stop the loop with exit code `2` and sanitized diagnostics.
Invocation, validation, and configuration failures also exit with code `2`.

The caller needs these queue-scoped permissions for the commands it uses:

- `sqs:SendMessage` for `send`
- `sqs:ReceiveMessage` and `sqs:DeleteMessage` for `receive`
- `sqs:GetQueueAttributes` for `check`

`queue.sh` also needs `cloudformation:DescribeStackResource`. These local caller
permissions are independent of the Lambda roles. Intake remains send-only for SQS, TigerBeetle processor has
TigerBeetle queue-scoped polling and Completion queue-scoped send permissions,
the Completion processor has Completion queue-scoped polling permissions, and query has no
SQS permissions.

If `sqs: missing or invalid configuration` is emitted, the local command
implementation could not load its AWS settings. `queue.sh` supplies the
resolved queue URL under the requested logical resource ID, temporary
credentials, and region, and validates that the URL is non-empty. Confirm the
queue name, `PROFILE`, `REGION`, and `STACK_NAME`. Configuration is checked
before Operation input is parsed; AWS failures after configuration loading
instead report `sqs: AWS request failed`.

## 12. Update the deployed Lambda code

After changing Zig source code, rebuild and repackage:

```sh
zig build package --release -Darch=arm
```

Then redeploy the stack:

```sh
sam deploy --profile dev --region ca-central-1
```

SAM uses the packages to update the CloudFormation-managed Lambda functions.

## 13. Delete the SAM stack

Explicit owned-resource teardown is a separate mode:

```sh
./deploy.sh --cleanup \
  --stack-name aws-lambda-zig-demo \
  --profile dev \
  --region ca-central-1
```

**This permanently deletes owned data.** Cleanup removes the deployed SAM-managed
functions and roles, Operations and Events, every counter in an owned counter
table, all six queues and their messages, the HTTP API and stage, invocation
permissions, the API access-log group and its remaining records, its delivery
policy, and the remaining stack resources. It preserves a referenced counter table and every
counter in that table, regardless of the selected counter ID.

Cleanup accepts only stack/profile/Region selection. It rejects `--dev`,
`--dry-run`, build and configuration flags, URL-check flags, custom deployment
controllers, and invocation through `wireguard-gateway-setup.sh`. It requires
AWS CLI, `jq`, Bash, and a fresh SSO login using the selected profile. It does
not require Zig, SAM, Lambda archives, PASETO keys, counter initialization, or a
working counter record. Ordinary full deployment never invokes this mode.

When the gateway is enabled or retained cleanup is in progress, cleanup first
reuses the guarded disable sequence: verify ownership of the old EIGW and IPv6
route, detach the deployed TigerBeetle processor while retaining network cleanup
resources and ENI-management IAM, wait for the current function and every
published version to detach and for zero Lambda ENIs on the retained security
group, then remove retained resources. The VPC wait retains its approximately
20-minute bound and `VPC_CLEANUP_MAX_ATTEMPTS`/`VPC_CLEANUP_POLL_SECONDS` controls.
Any failed inspection, unresolved version/ENI, or failed update stops teardown
before deleting dependent resources or tables. Rerun `--cleanup` to resume.
Saved optional gateway parameters disappear with the stack, so cleanup omits
the separate parameter-reset update used by gateway-only disablement.

These prerequisite updates use the deployed template with
[`UpdateStack --use-previous-template`](https://docs.aws.amazon.com/cli/latest/reference/cloudformation/update-stack.html).
Only `EnableWireGuardGateway` and `RetainTigerBeetleProcessorVpcCleanupResources`
change; all other parameters use `UsePreviousValue=true`, preserving deployed
function names, code, allocator binding, and authentication settings. The
controller receives teardown and exit-cleanup phases without deployment planning,
code deployment, or output/smoke phases. Gateway-only disablement remains
available through `./wireguard-gateway-setup.sh --disable`.

The helper prints and pins the inspected immutable stack ID before mutation.
It issues a normal `DeleteStack`, waits with the
[bounded AWS deletion waiter](https://docs.aws.amazon.com/cli/latest/reference/cloudformation/wait/stack-delete-complete.html)
(30-second polls, up to 120 failed checks), then verifies every automatically
paginated `ListStackResources` result is `DELETE_COMPLETE`. Retained/skipped,
failed, unknown, empty, or unreadable results fail verification. It never uses
force deletion or deletes resources outside CloudFormation ownership. The
operator needs `cloudformation:DescribeStacks`, `ListStackResources`, `DeleteStack`,
and, when WireGuard is active/retained, `UpdateStack`, existing Lambda/EC2
inspection permissions and permissions for the stack's resource lifecycle.
Runtime IAM is unchanged.

An active non-deletion stack update stops cleanup. `DELETE_IN_PROGRESS` resumes
the waiter without reissuing deletion; `DELETE_FAILED` retries normal deletion.
After interruption, repeat the command. To verify a stack already deleted, pass
the printed immutable ID as `--stack-name`; CloudFormation retains its
[resource history for up to 90 days](https://docs.aws.amazon.com/cli/latest/reference/cloudformation/list-stack-resources.html).
An explicit stack-not-found response reports already absent without claiming
resource-level verification or searching for orphan resources. Access, transport,
and malformed-response failures remain errors. A failed verification requires
inspection of that stack ID and its events; cleanup offers no orphan-removal or
force-delete path.

This deletes only resources owned by the SAM stack. The operations table has
`DeletionPolicy: Delete` and `UpdateReplacePolicy: Delete`, so deleting the
stack or replacing the table permanently deletes its data. Point-in-time
recovery is disabled; this demo configuration provides no recovery capability.
Events and the owned counter table also use `Delete` policies. Stack deletion
permanently removes Events and every counter in an owned table; referenced
counter tables remain with their owner. Stack cleanup deletes the five source
queues, the shared dead-letter queue, and all messages in those queues.

Recreating AWS tables does not reset the externally hosted TigerBeetle state or
repair lost allocator history. Native accounts and transfers can still contain
previous ledger values after Events or counters disappear. This helper provides
no native reset, counter recycling, allocator repair, or automatic reconciliation;
creating or initializing a new table/ID is not recovery of an established allocator.

The guarded disable terminates the EC2 gateway, releases its Elastic IP,
removes both stack-owned routes and security groups, and deletes the
stack-owned EIGW, launch template, IAM role, and instance profile. It never
deletes the external VPC/subnet IPv6 associations, VPC, subnets, route table,
network ACL, or DNS configuration. The gateway private/public SSM parameters
are also intentionally external and are not deleted. The workstation keys and
TigerBeetle process and data remain workstation-owned and untouched.

After confirming that neither the gateway nor its keys will be reused, the
operator can explicitly delete both external parameters and securely remove the
local key files according to workstation policy:

```sh
aws ssm delete-parameters \
  --names \
    '/<stack-name>/wireguard/gateway-private-key' \
    '/<stack-name>/wireguard/gateway-public-key' \
  --profile dev \
  --region ca-central-1
rm -f '<private-key-directory>/gateway.private' \
  '<private-key-directory>/gateway.public' \
  '<private-key-directory>/workstation.private' \
  '<private-key-directory>/workstation.public'
rmdir '<private-key-directory>'
```

## Security note

This demo exposes one public HTTP API. Intake and Query require a valid
PASETO. GitHub exchange and managed sign-in open enrollment to GitHub
accounts that authorize the deployment's OAuth App.
Invocation grants are scoped to the API and routes. Processors are invoked
from SQS. [GitHub exchange deployment and enrollment](#direct-github-token-exchange)

When the gateway is enabled, IPv4 UDP/51820 is deliberately open from
`0.0.0.0/0` because the NAT public address of the development workstation is
not predictable. WireGuard authenticates the configured peer and remains
silent to unauthenticated handshakes, but removing a security-group source
filter increases exposure to UDP scanning and floods and to future kernel or
WireGuard vulnerabilities. The gateway opens no IPv6 ingress, SSH, public
TigerBeetle TCP port, or other public ingress. Keep the gateway disabled when
it is not needed and account for its EC2 and Elastic IP cost while enabled.

TigerBeetle processor's IPv6 TCP/443 egress to `::/0` can reach public IPv6 HTTPS
destinations; it is not the private-only, endpoint-policy boundary an SQS
interface endpoint would provide. Queue-scoped IAM grants `SendMessage` on
`TigerBeetleCompletionQueue` and `SeatReservationCompletionQueue` for result
delivery. The EIGW adds no fixed hourly or processing charge, but ordinary
data-transfer, SQS, Lambda, EC2, and Elastic IP charges still apply.

No private WireGuard key is a CloudFormation parameter, template value, tag,
log, or stack output. The instance role can read only the configured external
SSM parameter and intentionally has no `kms:Decrypt` permission because the
workflow uses the AWS-managed `aws/ssm` key.
