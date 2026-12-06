# Architecture Overview

## Purpose

The `aws_xray_sdk_dart` package provides distributed tracing support for Dart applications using AWS X-Ray semantics. It offers:

- automatic tracing of outbound `dart:io` HTTP requests,
- Package HTTP (`package:http`) tracing,
- adapter-based instrumentation for Smithy AWS SDK clients,
- Lambda `provided:al2023` subsegment support,
- pluggable sampling and UDP delivery to the X-Ray daemon.

For exact runtime contracts and edge-case behavior, see
[`tracing-behavior.md`](tracing-behavior.md).

## Core components

### Public API

- `XRayTracer`
  - central trace context for one service instance.
  - manages active segment/subsegment state via Dart `Zone`.
  - `trace(name, fn)` is the one-call entry point: creates the segment, runs
    `fn` (which may return a value or a `Future`) inside the trace zone, closes,
    and sends. Accepts `user:`, `httpMethod:`/`urlPath:` (sampling inputs), and
    `traceHeader:` — the incoming `X-Amzn-Trace-Id`, whose `Root=`/`Parent=`
    continue the caller's distributed trace and whose `Sampled=1`/`Sampled=0`
    decides sampling unless the tracer has `trustUpstreamSampling: false`
    (see [Sampling](#sampling)); an unparseable `Root=` starts a fresh trace.
  - one tracer per process is the supported setup. The trace context lives in
    the zone, so instrumentation inside a trace records into it and reports
    diagnostics to the tracer that opened it (the owner), whichever tracer
    the instrumentation was built with.
  - also exposes `run` (for pre-built segments; `sampled:` applies a known decision and skips the sampler), `runLambda`, `beginSegment`, `closeSegment`, `beginSubsegment`, `endSubsegment`, and `failSubsegment`.
  - `captureAsync(name, fn)` runs a block as a **nested** subsegment, and `annotate` / `annotateAll` / `addMetadata` mutate the entity currently being traced.
  - `currentSegment` / `currentTraceId` read the active trace context inside a `trace` / `run` / `runLambda` zone (both `null` outside one); `recordSegmentHttp` attaches HTTP request/response data to the root segment.

- `TraceContext`
  - the live handle passed to a `captureAsync` block: `annotate`, `addMetadata`, `setError`, `setFault`.
  - the only public surface of the runtime entity tree (the mutable `TraceScope` is internal).

- `XRay`
  - facade for integration helpers.
  - `configure({fromEnv, serviceName, sampling, trustUpstreamSampling, onSendError, onSampledDrop, onDiagnostic, tracer, patchDartIoHttp})` — one-call, **idempotent** setup (the tracer options are ignored when a prebuilt `tracer` is passed): parses `AWS_XRAY_DAEMON_ADDRESS` (IPv6-safe) and `AWS_LAMBDA_FUNCTION_NAME`, installs the process-wide default tracer, and patches HTTP. `reset()` returns to the unconfigured state.
  - `tracer` getter/setter — the process-wide default `XRayTracer`; a **no-op** that discards everything until configured, so instrumentation runs unconditionally. `isConfigured` reports whether a real tracer is installed.
  - `trace(name, fn)` / `capture(name, body)` — static facades over the global
    tracer's `trace` / `captureAsync`, so after `configure()` the full trace
    lifecycle needs no tracer threading; `annotate(map)` / `metadata(key, value)`
    add data to whatever is currently traced. All are safe no-ops before
    `configure()` runs.
  - `patchHttp(tracer)` and `unpatchHttp()` for global `dart:io` HTTP patching.
  - `untracedHttpClient()` to build an unwrapped transport when tracing should be avoided.
  - `httpClientFor(tracer)` / `aws()` to wrap a `package:http` client (for `aws_client` / `aws_*_api`); `aws()` uses the global default tracer.
  - `runLambdaInvocation(capture, name, fn, {tracer})` — runs one Lambda invocation, parenting under the function facade when the captured header has a valid parent id, or otherwise reporting `lambda_context_missing` (once per capture) and starting a fresh segment under a new trace id. `fn` may return a value or a `Future`; pass `tracer:` to pin an instance instead of the global.
  - `registerClient` / `fromClient` for Smithy AWS SDK client wrapping. Registering a type again replaces the earlier registration for later `fromClient` calls (last registration wins).

- `LambdaTraceCapture`
  - captures the `Lambda-Runtime-Trace-Id` header for custom Lambda runtimes and exposes a parsed `LambdaTraceContext` for `runLambda`.

### Models

- `TraceId`, `Segment`, `Subsegment` represent X-Ray trace documents.
- `HttpData`, `AwsData`, `Cause` model X-Ray metadata blocks.
- Both `Segment` and `Subsegment` carry an optional `http` block (`HttpData`); on the root segment it is populated by the server middleware.
- `Segment` serialization supports split UDP payloads for large traces.

### Transport

- `Sender` is the transport abstraction.
- `UdpSender` is the default transport
  - sends segments and subsegment documents over UDP to the X-Ray daemon.
  - resolves host name and binds sockets for IPv4/IPv6 as needed.
- `segment_encoder.dart`
  - encodes a segment into one or more JSON payloads with the X-Ray UDP header.
  - emits independent subsegment documents when payloads exceed the 65507-byte UDP datagram cap.

## HTTP tracing

### Automatic dart:io tracing

- `XRay.patchHttp(tracer)` installs `XRayHttpOverrides` as the global `HttpOverrides`.
- Every new `HttpClient` created after patching is wrapped by `XRayHttpClient`.
- `XRayHttpClient`:
  - opens a subsegment for each outbound request,
  - injects `X-Amzn-Trace-Id` and records `http.request.traced = true` on
    completed response paths,
  - records request/response metadata,
  - closes subsegments after the body is fully consumed,
  - emits an `metadata.xray.incomplete = true` subsegment at trace finalization
    if the response body is never consumed,
  - marks failures as faulted and synthesizes a remote HTTP cause for error
    status responses that do not throw.

### package:http tracing

- `XRayBaseClient` wraps `http.BaseClient` from `package:http`.
- It provides the same tracing behavior as `dart:io` tracing with AWS-specific metadata extraction for AWS hosts.
- AWS requests receive `aws` namespace handling and resource naming for service map visibility.
- AWS response metadata includes `aws.request_id`, derived `aws.region`, resource
  names, AWS error causes, and AWS throttle detection by error code.
- The operation name is parsed from `X-Amz-Target` (JSON protocols) or the
  `Action` form field (query protocols); for REST-JSON endpoints whose action
  lives in the URL path, the Lambda data-plane `Invoke` call is recognized
  (`/2015-03-31/functions/{name}/invocations` → operation `Invoke`,
  `aws.function_name`, and a `resource_names` entry so the invoked function is
  its own service-map node).
- `XRayBaseClient` mutates the `http.BaseRequest` it sends to inject
  `X-Amzn-Trace-Id`; callers should treat request instances as single-use.
- `XRay.httpClientFor(tracer, {inner})` is a convenience that wraps an
  `http.Client` with `XRayBaseClient` — the supported path for tracing
  `package:http`-based AWS SDKs (`aws_client` / the agilord `aws_*_api`
  packages) that accept an `http.Client`. AWS-aware naming and resource
  extraction apply automatically for `*.amazonaws.com` hosts.

### Avoiding double instrumentation

- `package:http`'s `IOClient` is backed by a `dart:io` `HttpClient`. When
  `patchHttp` is active, that inner client is an `XRayHttpClient`, so a request
  sent through `XRayBaseClient` (or `XRay.fromClient`) would otherwise be traced
  twice — once richly by the wrapper, once as a bare host-named subsegment by
  the global patch.
- To prevent this, `XRayBaseClient` and `XRayInterceptor` run their inner send
  inside `runWithoutDartIoTracing` (a `Zone` flag in `context/trace_suppression.dart`).
  `XRayHttpClient.openUrl` checks that flag and stands down, leaving exactly one
  subsegment (the wrapper's).
- `XRay.untracedHttpClient()` remains available for the rarer case of a client
  that should emit **no** subsegment at all while a global patch is active.

## AWS SDK client instrumentation

- The SDK avoids a hard dependency on concrete AWS SDK types.
- Clients are registered with `XRay.registerClient<T>` using:
  - `requestAdapter` to extract operation metadata and inject trace headers,
  - `responseAdapter` to extract status, content length, request id, region, and
    optional AWS error code,
  - `rebuild` to reconstruct a new wrapped client instance.
- `XRay.fromClient<T>(client, tracer)` uses `XRayInterceptor` to wrap the underlying send function.
- This adapter-based registry enables tracing of arbitrary Smithy-based AWS clients while keeping the package lightweight.
- Registered namespaces are normalized to valid X-Ray subsegment namespaces:
  `aws` for AWS clients and `remote` for other downstream clients.

## Lambda integration

- `XRayTracer.runLambda` supports AWS Lambda custom runtimes using the `provided:al2023` model.
- Instead of emitting a top-level segment, it emits an independent subsegment document parented to Lambda's auto-created function segment.
- `encodeSubsegmentDoc` injects `type: subsegment`, `parent_id`, and `trace_id` required by X-Ray.
- This avoids competing with the Lambda runtime's root segment and preserves trace linkage.
- `LambdaTraceCapture` captures the `Lambda-Runtime-Trace-Id` header (which carries the trace id of Lambda's auto-created segment) by overriding the global `package:http` client for a zone via `http.runWithClient`. Its `context()` returns a parsed `LambdaTraceContext` (`traceId`, `parentId`, `sampled`) to pass to `runLambda` — a capture path that needs no runtime fork. The runtime-specific handler glue stays with the caller, since it depends on the chosen runtime package. **Do not** use the `_X_AMZN_TRACE_ID` env var (it carries the incoming request's trace, breaking parent→child linkage).

## Incoming request tracing

- `handleTraced` provides request-side tracing for `dart:io` servers.
- It extracts `x-amzn-trace-id`, reuses the upstream trace ID and parent ID when present, and runs the handler inside `XRayTracer.run`.
- It forwards the request method and path into `XRayTracer.run`, so path/method-based sampling rules can match (rather than the `UNKNOWN` / `/` defaults).
- It records request (`method`, `url`, `traced`) and response (`status`, `content_length`) data on the segment's `http` block via `XRayTracer.recordSegmentHttp`, so the node appears in the X-Ray service map. `url` is the full request URL (`requestedUri`, scheme://host/path) per the X-Ray schema. `content_length` reflects the length the handler declared on the response (absent when unset), not bytes written. When the handler throws before setting a status, the response block is omitted so a faulted segment is not mislabelled with the `dart:io` default `200`.
- It honors the incoming `Sampled=1`/`Sampled=0` unless the tracer has `trustUpstreamSampling: false`; for `Sampled=?`, no flag, or no header the sampler decides.
- It sets the `x-amzn-trace-id` response header with the decision used (`Sampled=0|1`, answering a caller's `Sampled=?`) at zone entry, before the handler runs, because a handler normally closes the response and headers are then immutable. The decision is read inside the run zone so an unsampled trace is correctly marked `Sampled=0`. A handler that sets its own `x-amzn-trace-id` replaces it.

## Sampling

- The package defines a pluggable `SamplingStrategy` interface.
- Default implementation is `FixedRateSampler(0.05)`.
- A `ReservoirSampler` is also included for more advanced sampling behavior.
- Sampling is decided once on trace entry (`XRayTracer.trace` and `handleTraced` delegate to `run`) and stored in the zone, ensuring consistency for all downstream subsegments.
- `run(sampled:)` is the single mechanism: a non-null value is used as-is and the strategy is not called; null lets the strategy decide.
- `trace()` and `handleTraced` pass the incoming header's `Sampled=1`/`Sampled=0` (null for `?`, a missing or unknown flag, or no header) when the tracer's `trustUpstreamSampling` is true (the default, matching the official AWS SDKs). This keeps one decision across a distributed trace. Public-facing services (behind an internet-facing ALB, or an API Gateway REST API without active tracing) should set it to false so clients cannot force tracing; linkage is kept either way. The no-op default tracer never trusts upstream decisions, and the setting does not apply to `runLambda`, whose decision comes from the Lambda runtime.
- The bundled strategies are **local-only**: each isolate decides independently with no call to the X-Ray sampling API, and there is no centralized-rule fallback. `ReservoirSampler`'s budget is therefore per isolate, and is spent only by requests that arrive without an upstream decision. Outside any `run` zone the decision fails open (always sampled).

## Runtime entity model

- While a trace is active, the zone holds a mutable `TraceScope` tree (`context/trace_scope.dart`): the root scope mirrors the `Segment`, and each `captureAsync` call forks a child scope bound to a child `Zone`.
- Subsegments, annotations, and metadata accumulate on the current scope and are serialized onto the immutable `Segment` / `Subsegment` documents only when the scope closes — immutability is preserved at the serialization boundary, mutability is confined to the open scope.
- Annotations are validated at every entry point (`annotation.dart`): keys are sanitized to X-Ray's `[A-Za-z0-9_]` set and non-scalar values are coerced to strings (sanitize, never throw). Metadata is unvalidated (any JSON-serializable value) by design.
- `beginSubsegment` captures its parent scope in a per-trace registry keyed by id, so `endSubsegment` attaches it to the correct parent even when begin and end happen in different zones (e.g. an HTTP response body consumed after the request returns).
- The same registry stores latest-known open subsegment documents so finalization
  can close undrained HTTP spans once, mark them incomplete, and avoid duplicate
  attachment if a late close arrives later.
- Because each scope is zone-bound, concurrent `captureAsync` branches (e.g. under `Future.wait`) accumulate independently — no shared "current entity" pointer to corrupt.
- A scope is marked closed once it is serialized (and the root always at finalization). A later write to it (child, annotation, metadata, error/fault, HTTP data) is dropped and the first one per scope is reported as a `late_write` diagnostic to the trace owner. A late close of a span already swept as incomplete stays silent.

## Error handling and reliability

- All subsegments are closed in `finally` blocks or finalization sweeps so traces
  are emitted even when exceptions occur or response bodies are not consumed.
- `failSubsegment` records faulted spans and retains request metadata when transport or response errors happen.
- Closing a subsegment is idempotent; a second close or a late close after an
  incomplete sweep does not duplicate the id or overwrite the first outcome.
- Segment delivery is conditional on the sampling decision.
- Sender failures are contained at the tracer boundary. The tracer-built
  `UdpSender` reports local transport errors to `XRayTracer.onSendError` (at
  most once per send); a user-constructed `UdpSender` is silent by default and
  exposes an optional `onError` callback instead.
- Finalization (sweep, document assembly) never throws into the app. If it
  fails for a sampled trace, the trace is lost and reported once to
  `onSendError` with the segment as opened; an unsampled trace is not reported.
- Contained non-segment problems go to `onDiagnostic` (see
  [`tracing-behavior.md`](tracing-behavior.md#diagnostics-hook) for the codes).
  Inside a trace they are delivered to the tracer that owns the trace, stored
  under its own zone key, even when that tracer has no hook.

## Supported runtime constraints

- Targets Dart SDK `>=3.0.0 <4.0.0`.
- Uses `dart:io` and is intended for server and Lambda runtime environments.
- Not targeted for browser/web runtimes.
- Avoids `dart:mirrors` and does not require `build_runner`.

## Component diagram

```text
Application
   ├─> XRayTracer.trace(name, fn)        (or XRay.trace via the global tracer)
   │      └─ builds the Segment (fresh or continued from traceHeader), then:
   ├─> XRayTracer.run(segment, fn)
   │      ├─ active zone context (segment, state, scope, sampled, owner)
   │      ├─ sampling decision (run(sampled:) / upstream Sampled=, else sampler)
   │      ├─ segment close/send
   │      └─ TraceScope tree + pending subsegment registry
   ├─> XRay.patchHttp(tracer)
   │      └─ HttpOverrides.global = XRayHttpOverrides
   │            └─ XRayHttpClient wraps HttpClient
   ├─> XRayBaseClient(http.Client, tracer)
   │      └─ package:http request tracing
   └─> XRay.fromClient(AwsClient, tracer)
          └─ XRayInterceptor.wrap(innerSend)

XRayHttpClient / XRayBaseClient / XRayInterceptor
   └─ create subsegment -> inject X-Amzn-Trace-Id -> await response -> close, sweep, or fail

XRayTracer.closeSegment(segment)
   └─ UdpSender.send(segment)
         └─ SegmentEncoder.encode(segment)
             └─ payload bytes -> UDP datagram -> X-Ray daemon
```

## Runtime Flow Diagram

```mermaid
flowchart TD
  App[Application code] --> Run[XRayTracer.run or runLambda]
  Run --> Zone[Trace Zone]
  Zone --> Scope[TraceScope tree]
  Zone --> State[TraceState pending registry]
  App --> HTTP[Outbound HTTP/AWS call]
  HTTP --> Wrap{Instrumentation path}
  Wrap --> IO[XRayHttpClient]
  Wrap --> Base[XRayBaseClient]
  Wrap --> Smithy[XRayInterceptor]
  Base --> Suppress[runWithoutDartIoTracing]
  Smithy --> Suppress
  Suppress --> Inner[Inner dart:io transport stands down]
  IO --> Pending[Pending subsegment updated]
  Base --> Pending
  Smithy --> Pending
  Pending --> Close{Body/call completes?}
  Close -->|yes| Attach[Attach closed subsegment once]
  Close -->|no| Sweep[Finalization sweep marks incomplete]
  Attach --> Encode[SegmentEncoder]
  Sweep --> Encode
  Encode --> Sender[UdpSender or custom Sender]
```
