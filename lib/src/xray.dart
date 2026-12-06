import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'http/xray_base_client.dart';
import 'http/xray_http_overrides.dart';
import 'lambda/lambda_trace_capture.dart';
import 'diagnostic.dart';
import 'models/segment.dart';
import 'models/trace_id.dart';
import 'sampling/sampling_strategy.dart';
import 'sender/daemon_address.dart';
import 'sender/daemon_address_warning.dart';
import 'tracer.dart';
import 'wrappers/client_registry.dart';
import 'wrappers/resource_extractor.dart';
import 'wrappers/xray_interceptor.dart';

/// Top-level facade for the X-Ray client.
///
/// Use [fromClient] to wrap a Smithy AWS SDK client and [patchHttp] to
/// automatically trace all `dart:io` HTTP calls.
abstract final class XRay {
  XRay._();

  /// The process-wide default [XRayTracer].
  ///
  /// Returns the tracer installed by [configure] or the [tracer] setter; if
  /// none has been installed, returns a shared **no-op** tracer that discards
  /// everything. This lets `XRay`-based instrumentation (e.g. the zero-arg
  /// `XRayBaseClient`) run unconditionally — when tracing is unconfigured it
  /// simply does nothing.
  static XRayTracer get tracer => defaultTracer;

  /// Installs [value] as the process-wide default tracer (see [tracer]).
  ///
  /// Set to null to clear it (the no-op resumes). Mainly for tests and for
  /// callers that build their own tracer instead of calling [configure].
  static set tracer(XRayTracer? value) => defaultTracer = value;

  /// Whether a real (non-no-op) tracer has been installed via [configure] or
  /// the [tracer] setter.
  static bool get isConfigured => isDefaultTracerConfigured;

  /// Adds indexed [annotations] to the span currently being traced, using the
  /// process-wide [tracer].
  ///
  /// A facade over `XRay.tracer.annotateAll(...)` so application code can add
  /// request-scoped annotations (request id, operation, environment, …) without
  /// importing or holding an [XRayTracer]. Annotations are searchable via X-Ray
  /// filter expressions; keys and values are sanitized per [XRayTracer.annotate].
  ///
  /// No-ops safely when there is no active trace, so it is always safe to call:
  /// ```dart
  /// XRay.annotate({'operationId': id, 'environment': env});
  /// ```
  static void annotate(Map<String, Object> annotations) =>
      defaultTracer.annotateAll(annotations);

  /// Adds non-indexed [value] under [key] to the span currently being traced,
  /// using the process-wide [tracer].
  ///
  /// A facade over `XRay.tracer.addMetadata(...)`. Metadata is not searchable
  /// but may be any JSON-serializable object. No-ops safely off-trace.
  static void metadata(String key, Object value,
          {String namespace = 'default'}) =>
      defaultTracer.addMetadata(key, value, namespace: namespace);

  /// Traces [fn] as a complete segment named [name] using the process-wide
  /// [tracer] — the shortest integration path:
  ///
  /// ```dart
  /// void main() async {
  ///   XRay.configure();
  ///   await XRay.trace('checkout', () async {
  ///     // HTTP and AWS calls in here become subsegments automatically.
  ///   });
  /// }
  /// ```
  ///
  /// A facade over [XRayTracer.trace]: pass the incoming `X-Amzn-Trace-Id`
  /// header as [traceHeader] to continue an upstream distributed trace, and
  /// [httpMethod]/[urlPath] to inform the sampling decision. The header's
  /// `Sampled=` flag is honored unless the tracer was built with
  /// `trustUpstreamSampling: false` (see [configure]). Until [configure]
  /// runs, the default tracer is a no-op, so this is always safe to call; the
  /// no-op never honors an upstream `Sampled=1`, so outbound calls advertise
  /// `Sampled=0`.
  static Future<T> trace<T>(
    String name,
    FutureOr<T> Function() fn, {
    String? traceHeader,
    String httpMethod = 'UNKNOWN',
    String urlPath = '/',
    String? user,
  }) =>
      defaultTracer.trace(
        name,
        fn,
        traceHeader: traceHeader,
        httpMethod: httpMethod,
        urlPath: urlPath,
        user: user,
      );

  /// Wraps [body] as a nested subsegment named [name] on the process-wide
  /// [tracer] — a facade over [XRayTracer.captureAsync].
  ///
  /// Anything traced inside [body] (manual subsegments, auto-instrumented
  /// HTTP/AWS calls, nested [capture] blocks) becomes its child. An uncaught
  /// error marks the subsegment faulted and rethrows. Off-trace it follows the
  /// tracer's `ContextMissingPolicy` and runs [body] untraced.
  ///
  /// ```dart
  /// await XRay.trace('order', () async {
  ///   await XRay.capture('validate', (span) async {
  ///     span.annotate('orderId', id);
  ///   });
  /// });
  /// ```
  static Future<T> capture<T>(
    String name,
    Future<T> Function(TraceContext span) body, {
    String namespace = 'local',
  }) =>
      defaultTracer.captureAsync(name, body, namespace: namespace);

  /// One-call setup: builds a tracer, installs it as the process-wide default
  /// ([tracer]), and patches `dart:io` HTTP ([patchHttp]).
  ///
  /// **Idempotent** — calling it again is a no-op and returns the already-
  /// installed tracer, so it is safe to call from multiple entry points or
  /// repeatedly in tests (use [reset] to force re-configuration).
  ///
  /// When [fromEnv] is true (the default) the standard AWS environment is read:
  ///  * `AWS_XRAY_DAEMON_ADDRESS` → daemon address (`host:port`, `[v6]:port`,
  ///    bare IPv6, or `tcp:… udp:…`, using the `udp:` part); malformed values
  ///    fall back to `127.0.0.1:2000` and are reported once, as a
  ///    `daemon_address_invalid` diagnostic to [onDiagnostic] or, with no hook,
  ///    as one line on `stderr` (the sanitized, shortened value is echoed;
  ///    unset or empty values report nothing, and a closed `stderr` is
  ///    ignored). It is reported once per install: a second call is a no-op,
  ///    and [reset] then [configure] warns again;
  ///  * `AWS_LAMBDA_FUNCTION_NAME` → default service name.
  ///
  /// Explicit [serviceName], [sampling], or a fully built [tracer] override the
  /// environment. [onSendError], [onSampledDrop] and [onDiagnostic] are passed
  /// to the tracer built here (see [XRayTracer] for their contracts); like
  /// [serviceName] and [sampling] they are ignored when [tracer] is supplied.
  /// [trustUpstreamSampling] (default `true`) controls whether an incoming
  /// header's `Sampled=` decision is honored (see
  /// [XRayTracer.trustUpstreamSampling]); set it to `false` on public-facing
  /// services, such as those behind an internet-facing ALB or an API Gateway
  /// REST API with tracing disabled. It is also ignored when [tracer] is
  /// supplied. Pass [patchDartIoHttp] = false to skip the global HTTP patch.
  static XRayTracer configure({
    XRayTracer? tracer,
    String? serviceName,
    SamplingStrategy? sampling,
    void Function(Segment segment, Object error)? onSendError,
    void Function(Segment segment)? onSampledDrop,
    void Function(XRayDiagnostic diagnostic)? onDiagnostic,
    bool trustUpstreamSampling = true,
    bool fromEnv = true,
    bool patchDartIoHttp = true,
  }) {
    final existing = _resolveInstalled();
    if (existing != null) return existing;

    final env = fromEnv ? Platform.environment : const <String, String>{};
    final (host, port) = parseDaemonAddress(env['AWS_XRAY_DAEMON_ADDRESS']);
    if (tracer == null) {
      warnIfDaemonAddressInvalid(env['AWS_XRAY_DAEMON_ADDRESS'],
          onDiagnostic: onDiagnostic);
    }
    final name =
        serviceName ?? env['AWS_LAMBDA_FUNCTION_NAME'] ?? 'dart-service';

    final built = tracer ??
        XRayTracer(
          serviceName: name,
          sampling: sampling,
          daemonHost: host,
          daemonPort: port,
          onSendError: onSendError,
          onSampledDrop: onSampledDrop,
          onDiagnostic: onDiagnostic,
          trustUpstreamSampling: trustUpstreamSampling,
        );

    defaultTracer = built;
    if (patchDartIoHttp) patchHttp(built);
    return built;
  }

  /// Clears the installed default tracer and removes the HTTP patch, returning
  /// to the unconfigured (no-op) state. Intended for tests.
  static void reset() {
    unpatchHttp();
    defaultTracer = null;
  }

  static XRayTracer? _resolveInstalled() =>
      isDefaultTracerConfigured ? defaultTracer : null;

  /// Wraps [client] with X-Ray tracing and returns an instrumented copy.
  ///
  /// The client type [T] must have been registered via [registerClient]
  /// before calling this method.
  ///
  /// [fromClient] constructs an [XRayInterceptor] from the descriptor and
  /// passes its `wrap` function to the consumer-supplied `rebuild` callback.
  /// The consumer extracts their client's underlying send function, passes it
  /// through `wrapSend`, and installs the result back into a new client
  /// instance — without any knowledge of this class.
  ///
  /// Example:
  /// ```dart
  /// final ddb = XRay.fromClient(DynamoDbClient(...), tracer: tracer);
  /// ```
  static T fromClient<T extends Object>(T client,
      {required XRayTracer tracer}) {
    final descriptor = clientRegistry[T] as ClientDescriptor<T>?;
    if (descriptor == null) {
      throw StateError(
        'No XRay client descriptor registered for $T. '
        'Call XRay.registerClient<$T>(...) before using fromClient.',
      );
    }

    final interceptor = XRayInterceptor<Object, Object>(
      tracer: tracer,
      namespace: descriptor.namespace,
      extractor: descriptor.extractor,
      requestAdapter: descriptor.requestAdapter,
      responseAdapter: descriptor.responseAdapter,
      errorStatus: descriptor.errorStatus,
    );

    return descriptor.rebuild(client, interceptor.wrap);
  }

  /// Registers a Smithy client type so [fromClient] can wrap it.
  ///
  /// [namespace] defaults to `aws`.
  /// [extractor] defaults to the built-in extractor for [T] if available.
  ///
  /// [requestAdapter] and [responseAdapter] extract tracing metadata from the
  /// client's type-erased request and response objects. Consumers cast to
  /// their concrete types internally. [responseAdapter] may return null for
  /// optional `contentLength`, `requestId`, `region`, and `errorCode` fields.
  ///
  /// [rebuild] receives the original client and a [XRayWrapFn]. It must
  /// extract the client's underlying send function, pass it through [wrapSend],
  /// and return a new client using the intercepted send.
  ///
  /// [errorStatus] is optional. Smithy clients throw on 4xx as well as 5xx;
  /// return the HTTP status carried by the thrown error so a 4xx is recorded
  /// as an error (429 as a throttle) rather than a fault. Return null when
  /// unknown; a null, sub-400 status, or throwing hook falls back to fault.
  ///
  /// Call once at application startup, before any [fromClient] call. The last
  /// registration wins: registering [T] again replaces the earlier
  /// descriptor for later [fromClient] calls; clients already wrapped keep
  /// the descriptor they were built with.
  /// ```dart
  /// XRay.registerClient<DynamoDbClient>(
  ///   requestAdapter: (req) { final r = req as DdbReq; return (...); },
  ///   responseAdapter: (res) { final r = res as DdbRes; return (...); },
  ///   rebuild: (client, wrapSend) {
  ///     final inner = (req) => client.rawSend(req as DdbReq);
  ///     return client.copyWith(httpSend: wrapSend(inner));
  ///   },
  /// );
  /// ```
  static void registerClient<T extends Object>({
    String? namespace,
    ResourceExtractor? extractor,
    required SmithyRequestAdapter<Object> Function(Object) requestAdapter,
    required SmithyResponseAdapter<Object> Function(Object) responseAdapter,
    required T Function(T original, XRayWrapFn wrapSend) rebuild,
    int? Function(Object error)? errorStatus,
  }) {
    final resolvedNamespace = _traceNamespace(namespace ?? 'aws');
    final resolvedExtractor =
        extractor ?? builtInExtractors[T.toString()] ?? defaultExtractor;

    clientRegistry[T] = ClientDescriptor<T>(
      namespace: resolvedNamespace,
      extractor: resolvedExtractor,
      requestAdapter: requestAdapter,
      responseAdapter: responseAdapter,
      rebuild: rebuild,
      errorStatus: errorStatus,
    );
  }

  /// Patches `dart:io` globally so every [HttpClient] created from now on
  /// is wrapped with [XRayHttpClient].
  ///
  /// Chains any existing [HttpOverrides.global] so other patches are preserved.
  /// Idempotent while the X-Ray layer is the current override: calling it
  /// again replaces that layer instead of nesting a second one, so each
  /// request is traced once, [tracer] takes effect, and a single
  /// [unpatchHttp] restores the pre-patch overrides. If other overrides were
  /// installed on top of the X-Ray layer since, a new layer is added on top.
  static void patchHttp(XRayTracer tracer) {
    final current = HttpOverrides.current;
    final previous = current is XRayHttpOverrides ? current.previous : current;
    HttpOverrides.global = XRayHttpOverrides(tracer, previous);
  }

  /// Removes the X-Ray `dart:io` HTTP patch, restoring the previous overrides.
  static void unpatchHttp() {
    final current = HttpOverrides.current;
    if (current is XRayHttpOverrides) {
      HttpOverrides.global = current.previous;
    }
  }

  /// Wraps a `package:http` [http.Client] with X-Ray tracing.
  ///
  /// A convenience for `XRayBaseClient(inner, tracer)`. Use it as the
  /// underlying HTTP client for `package:http`-based AWS SDKs (e.g.
  /// `aws_client` / the agilord `aws_*_api` packages), which accept an
  /// `http.Client` — every request they make is then traced, with AWS-aware
  /// subsegment naming and resource extraction (operation, table/queue/bucket)
  /// for `*.amazonaws.com` hosts.
  ///
  /// ```dart
  /// // aws_*_api clients take a `client:` argument:
  /// final dynamoDB = DynamoDB(
  ///   region: 'us-east-1',
  ///   client: XRay.httpClientFor(tracer),
  /// );
  /// ```
  ///
  /// [inner] defaults to a fresh `http.Client()`. When [tracer] is null the
  /// process-wide [tracer] is resolved **per request**, so a client handed out
  /// before [configure] runs still traces afterward — order-independent. Pass an
  /// explicit [tracer] only to pin one. Tracing is gated on the active
  /// [XRayTracer.run] zone: outside one, requests pass through untraced.
  static http.Client httpClientFor(XRayTracer? tracer, {http.Client? inner}) =>
      XRayBaseClient(inner ?? http.Client(), tracer);

  /// Returns a pre-wrapped `http.Client` for AWS SDKs, using the process-wide
  /// default [tracer].
  ///
  /// Zero-config shorthand for `httpClientFor(null, inner: inner)` — hand it to
  /// any `aws_client` / `aws_*_api` client's `client:` argument so all its
  /// calls are traced once `XRay.configure` has run. The tracer is resolved per
  /// request, so this is safe to call before `configure` (e.g. in a field
  /// initializer or constructor):
  ///
  /// ```dart
  /// final ddb = DynamoDB(region: 'us-east-1', client: XRay.aws());
  /// ```
  static http.Client aws({http.Client? inner}) =>
      XRayBaseClient(inner ?? http.Client());

  /// Runs a single Lambda invocation [fn] correctly traced, using the trace
  /// context [capture] sniffed from the runtime's `Lambda-Runtime-Trace-Id`
  /// header.
  ///
  /// The header is read once per call, so the trace id, parent id and sampled
  /// flag all come from the same snapshot. When it carries a valid parent id,
  /// the work is parented under Lambda's auto-created `AWS::Lambda::Function`
  /// segment via [XRayTracer.runLambda].
  ///
  /// Otherwise (no header was captured, or its `Parent=` is malformed) the
  /// handler cannot be linked to Lambda's segment. Inside a real Lambda this
  /// usually means the runtime loop is not running inside `capture.run(...)`.
  /// The tracer's `onDiagnostic` hook then receives a `lambda_context_missing`
  /// diagnostic (at most once per [capture]; nothing is printed when no hook
  /// is set), and a fresh top-level segment is started via [XRayTracer.run]
  /// with a newly generated trace id, never the header's `Root=`, so it does
  /// not appear as a second top-level segment in Lambda's trace. The header's
  /// `Sampled=1` / `Sampled=0` flag is honoured; without one the tracer's
  /// sampling strategy decides.
  ///
  /// Uses the process-wide [XRay.tracer] by default, so [configure] should run
  /// first; pass [tracer] to pin a specific instance instead (e.g. in tests).
  /// [fn] may return a value or a `Future` — handler actions drop in directly.
  ///
  /// The runtime-specific handler glue (extracting [functionName] and the event)
  /// stays with the caller; this collapses the open/close/parent-decision into
  /// one call. Drive the runtime loop inside `capture.run(...)` so the header is
  /// captured:
  ///
  /// ```dart
  /// final capture = LambdaTraceCapture();
  /// await capture.run(() => invokeAwsLambdaRuntime([
  ///   FunctionHandler(name: 'h', action: (ctx, event) =>
  ///     XRay.runLambdaInvocation(capture, ctx.functionName,
  ///       () => handle(ctx, event))),
  /// ]));
  /// ```
  static Future<T> runLambdaInvocation<T>(
    LambdaTraceCapture capture,
    String functionName,
    FutureOr<T> Function() fn, {
    XRayTracer? tracer,
  }) {
    final t = tracer ?? XRay.tracer;
    Future<T> run() async => await fn();
    final snap = lambdaHeaderSnapshot(capture);
    final parentId = snap.parentId;
    if (parentId != null) {
      return t.runLambda(
        snap.traceId,
        parentId,
        functionName,
        run,
        sampled: snap.sampled ?? true,
      );
    }
    if (claimMissingContextReport(capture)) {
      reportDiagnostic(
        t,
        'lambda_context_missing',
        'runLambdaInvocation found no valid parent id in the captured '
            'Lambda-Runtime-Trace-Id header; started a fresh top-level '
            'segment. Run the runtime loop inside LambdaTraceCapture.run.',
      );
    }
    final segment = Segment.begin(
      name: functionName,
      traceId: TraceId.generate(),
      origin: 'AWS::Lambda::Function',
    );
    return t.run(segment, run, sampled: snap.sampled);
  }

  /// Creates an [HttpClient] that is **not** traced by [patchHttp].
  ///
  /// When [patchHttp] is active, every `HttpClient()` created anywhere is
  /// wrapped with `XRayHttpClient`.
  ///
  /// You usually do **not** need this to avoid double-tracing: `XRayBaseClient`
  /// and `XRay.fromClient` already suppress the global patch while they send,
  /// so wrapping a plain `http.Client()` with them yields exactly one
  /// subsegment even under `patchHttp`.
  ///
  /// Reach for this only when you want a client that emits **no** X-Ray
  /// subsegment at all while a global patch is active — for example a
  /// health-check or polling client whose requests should stay out of traces:
  ///
  /// ```dart
  /// final untraced = IOClient(XRay.untracedHttpClient());
  /// await untraced.get(healthCheckUri); // no subsegment, even under patchHttp
  /// ```
  ///
  /// The returned client comes from the overrides that were in place before the
  /// X-Ray patch (or the platform default if none), so it bypasses
  /// [XRayHttpOverrides] entirely.
  ///
  /// Note: a bare `HttpClient()` constructor always consults
  /// [HttpOverrides.current], and `HttpOverrides.runZoned(..., createHttpClient:
  /// null)` chains back to the previously-active override — so naively it would
  /// still be re-wrapped by an active patch. To get a genuinely unwrapped
  /// client, this supplies an explicit factory that builds the platform-default
  /// client (`_DefaultHttpOverrides().createHttpClient`), or delegates to the
  /// pre-patch override when one existed.
  static HttpClient untracedHttpClient([SecurityContext? context]) {
    final current = HttpOverrides.current;

    // A non-XRay override is in effect (e.g. the consumer's own): honour it.
    if (current != null && current is! XRayHttpOverrides) {
      return current.createHttpClient(context);
    }

    // An XRay patch (or no override). Build the client with an explicit factory
    // so it is never routed back through XRayHttpOverrides.
    final previous = current is XRayHttpOverrides ? current.previous : null;
    final factory = previous != null
        ? previous.createHttpClient
        : _DefaultHttpOverrides().createHttpClient;
    return HttpOverrides.runZoned(
      () => HttpClient(context: context),
      createHttpClient: factory,
    );
  }
}

String _traceNamespace(String namespace) {
  if (namespace == 'aws' || namespace == 'remote') return namespace;
  if (namespace.startsWith('AWS::')) return 'aws';
  return 'remote';
}

/// A base [HttpOverrides] whose `createHttpClient` returns the platform-default
/// `dart:io` client (via `super`), with no tracing wrapper.
final class _DefaultHttpOverrides extends HttpOverrides {}
