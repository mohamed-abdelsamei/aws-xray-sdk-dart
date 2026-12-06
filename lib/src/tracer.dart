import 'dart:async';
import 'dart:io';
import 'diagnostic.dart';
import 'models/http_data.dart';
import 'models/segment.dart';
import 'models/subsegment.dart';
import 'models/trace_header.dart' show validParentId;
import 'models/trace_id.dart';
import 'sampling/fixed_rate_sampler.dart';
import 'sampling/sampling_strategy.dart';
import 'sender/noop_sender.dart';
import 'sender/segment_encoder.dart';
import 'sender/sender.dart';
import 'sender/udp_sender.dart';
import 'context/trace_scope.dart';

export 'context/trace_scope.dart' show TraceContext;

/// Internal dispatcher, hidden from the package barrel: delivers a diagnostic
/// to the `onDiagnostic` hook of the tracer that owns the active trace (the
/// one whose `run` / `runLambda` opened the current zone), or to [tracer]'s
/// hook outside any trace. The trace owner wins even when that tracer has no
/// `onDiagnostic` hook (the diagnostic is then dropped; there is no fallback
/// to [tracer]). A client pinned to another tracer therefore reports through
/// the trace it is called in. Work scheduled inside a trace (a `Timer`, an
/// un-awaited future) that runs after the trace ended keeps the trace's zone
/// and still reports to its owner. Never throws; a diagnostic raised while
/// the hook is already running is ignored.
void reportDiagnostic(
  XRayTracer tracer,
  String code,
  String message, {
  Object? error,
  StackTrace? stackTrace,
}) {
  final owner = Zone.current[_ownerKey];
  final target = owner is XRayTracer ? owner : tracer;
  deliverDiagnostic(target.onDiagnostic, code, message,
      error: error, stackTrace: stackTrace);
}

// Zone key for the active segment.
final _zoneKey = #_xraySegment;

// Zone key for the per-trace mutable state (root scope + pending subsegments).
final _stateKey = #_xrayState;

// Zone key for the current open scope (the root, or a captureAsync child).
final _currentScopeKey = #_xrayCurrentScope;

// Zone key for the tracer whose run() / runLambda() opened the trace.
final _ownerKey = #_xrayOwner;

// Zone key for the sampling decision made at run() entry.
final _sampledKey = #_xraySampled;

// Zone key for the [_SendReport] of the segment send in progress.
final _sendReportKey = #_xraySendReport;

// Zone key for the error a test forces at finalization (see
// [runWithFinalizationFaultForTesting]).
final _finalizationFaultKey = #_xrayFinalizationFault;

/// One segment send's failure report: forwards the first error to the
/// tracer's `onSendError` and ignores the rest (at most once per send).
final class _SendReport {
  _SendReport(this.segment, this.onSendError);
  final Segment segment;
  final void Function(Segment segment, Object error)? onSendError;
  bool _reported = false;

  void notify(Object error) {
    if (_reported) return;
    _reported = true;
    safeNotify(() => onSendError?.call(segment, error));
  }
}

/// Internal test seam, hidden from the package barrel: a tracer whose
/// self-built [UdpSender] uses the injected [resolver] / [socketFactory], so
/// transport failures can be exercised without a real socket.
XRayTracer newTracerWithUdpSeamsForTesting({
  required String serviceName,
  SamplingStrategy? sampling,
  ContextMissingPolicy contextMissingPolicy = ContextMissingPolicy.ignore,
  String daemonHost = '127.0.0.1',
  int daemonPort = 2000,
  void Function(Segment segment)? onSampledDrop,
  void Function(Segment segment, Object error)? onSendError,
  void Function(XRayDiagnostic diagnostic)? onDiagnostic,
  bool trustUpstreamSampling = true,
  Future<InternetAddress> Function(String host)? resolver,
  Future<RawDatagramSocket> Function(InternetAddressType family)? socketFactory,
}) =>
    XRayTracer._(
      serviceName: serviceName,
      sender: null,
      sampling: sampling,
      contextMissingPolicy: contextMissingPolicy,
      daemonHost: daemonHost,
      daemonPort: daemonPort,
      onSampledDrop: onSampledDrop,
      onSendError: onSendError,
      onDiagnostic: onDiagnostic,
      trustUpstreamSampling: trustUpstreamSampling,
      resolver: resolver,
      socketFactory: socketFactory,
    );

/// Internal test seam, hidden from the package barrel: runs [body] so that
/// every `run` / `runLambda` started inside it throws [fault] during
/// finalization (after the undrained-span sweep, before the segment is built
/// and sent). No public input can make finalization throw, so this is the only
/// way to exercise that path.
Future<T> runWithFinalizationFaultForTesting<T>(
  Object fault,
  Future<T> Function() body,
) =>
    runZoned(body, zoneValues: {_finalizationFaultKey: fault});

/// What to do when a subsegment is recorded but there is no active trace in
/// the current zone to attach it to (the data would otherwise be dropped).
///
/// `ignore` keeps the default fire-and-forget behavior (the data is dropped
/// silently). `logError` writes a diagnostic to `stderr`. `runtimeError`
/// throws a `StateError`, surfacing missing instrumentation early in tests.
///
/// Note: this does **not** affect the traced HTTP clients, which intentionally
/// pass requests through untraced when used outside a [XRayTracer.run] zone.
enum ContextMissingPolicy {
  ignore,
  logError,
  runtimeError,
}

// The process-wide default tracer, or null until one is installed (see
// [defaultTracer] / [XRay.configure]). Lives here, not on the XRay facade, so
// XRayBaseClient can resolve it without importing the facade (avoiding an
// import cycle).
XRayTracer? _defaultTracer;
XRayTracer? _noopTracer;

/// The process-wide default [XRayTracer]: the installed tracer, or a shared
/// no-op (discards everything) when none has been installed. Instrumentation
/// resolves this so it can run unconditionally and simply do nothing when
/// tracing is unconfigured.
///
/// Prefer the `XRay.tracer` / `XRay.configure` API over using this directly.
XRayTracer get defaultTracer =>
    _defaultTracer ?? (_noopTracer ??= XRayTracer._noop());

/// Installs (or clears, with null) the process-wide default tracer.
set defaultTracer(XRayTracer? value) => _defaultTracer = value;

/// Whether a real (non-no-op) default tracer has been installed.
bool get isDefaultTracerConfigured => _defaultTracer != null;

/// Central X-Ray tracing context.
///
/// Create one instance per service and share it across your application:
/// ```dart
/// final tracer = XRayTracer(serviceName: 'order-service');
/// ```
///
/// One tracer per process is the supported setup. The trace context lives in
/// the [Zone], not in the tracer, so instrumentation called inside a trace
/// records into that trace, and any diagnostic it raises goes to the
/// `onDiagnostic` hook of the tracer that opened it, even when the
/// instrumentation was built with a different tracer and even when that
/// tracer has no `onDiagnostic` hook. Work scheduled inside a trace (for
/// example a `Timer`) that runs after the trace ended still reports to that
/// trace's tracer, because it keeps the trace's zone. Outside any trace,
/// diagnostics go to the instrumentation's own tracer.
final class XRayTracer {
  XRayTracer({
    required String serviceName,
    Sender? sender,
    SamplingStrategy? sampling,
    ContextMissingPolicy contextMissingPolicy = ContextMissingPolicy.ignore,
    String daemonHost = '127.0.0.1',
    int daemonPort = 2000,
    void Function(Segment segment)? onSampledDrop,
    void Function(Segment segment, Object error)? onSendError,
    void Function(XRayDiagnostic diagnostic)? onDiagnostic,
    bool trustUpstreamSampling = true,
  }) : this._(
          serviceName: serviceName,
          sender: sender,
          sampling: sampling,
          contextMissingPolicy: contextMissingPolicy,
          daemonHost: daemonHost,
          daemonPort: daemonPort,
          onSampledDrop: onSampledDrop,
          onSendError: onSendError,
          onDiagnostic: onDiagnostic,
          trustUpstreamSampling: trustUpstreamSampling,
        );

  /// The single real-tracer constructor. [resolver] / [socketFactory] are
  /// test seams for the tracer-built [UdpSender], reachable only via
  /// [newTracerWithUdpSeamsForTesting] (hidden from the package barrel).
  XRayTracer._({
    required this.serviceName,
    required Sender? sender,
    required SamplingStrategy? sampling,
    required this.contextMissingPolicy,
    required String daemonHost,
    required int daemonPort,
    required this.onSampledDrop,
    required this.onSendError,
    required this.onDiagnostic,
    required this.trustUpstreamSampling,
    Future<InternetAddress> Function(String host)? resolver,
    Future<RawDatagramSocket> Function(InternetAddressType family)?
        socketFactory,
  })  : _sender = sender ??
            UdpSender(
              host: daemonHost,
              port: daemonPort,
              onError: _reportTransportError,
              resolver: resolver,
              socketFactory: socketFactory,
            ),
        _sampling = sampling ?? FixedRateSampler(0.05),
        _failOpen = true;

  /// Builds the shared no-op tracer. It never emits, so [isSampled] fails
  /// **closed** off-zone — keeping the outgoing `Sampled=` header consistent
  /// with the (absent) emission instead of advertising `Sampled=1` for a
  /// segment that will never arrive.
  XRayTracer._noop()
      : serviceName = 'unconfigured',
        contextMissingPolicy = ContextMissingPolicy.ignore,
        _sender = NoopSender(),
        _sampling = FixedRateSampler(0.0),
        _failOpen = false,
        onSampledDrop = null,
        onSendError = null,
        onDiagnostic = null,
        // Never adopt an upstream Sampled=1: this tracer emits nothing, so it
        // must not advertise a sampled hop downstream.
        trustUpstreamSampling = false;

  final String serviceName;

  /// Whether [trace] and `handleTraced` adopt the `Sampled=` decision carried
  /// by an incoming `X-Amzn-Trace-Id` header (default `true`, matching the
  /// official AWS X-Ray SDKs).
  ///
  /// When `true`, `Sampled=1` / `Sampled=0` is used as-is and the sampling
  /// strategy is not consulted; it runs only when the flag is `?`, missing,
  /// unrecognised, or there is no header. A header with an invalid `Root=`
  /// still starts a fresh trace, but its `Sampled=` decision is kept.
  ///
  /// Set it to `false` on public-facing services that receive headers from
  /// untrusted clients — anything behind an internet-facing ALB (which passes
  /// a client's `Sampled=` through unchanged) or an API Gateway REST API with
  /// tracing disabled — so a caller cannot force every request to be traced.
  /// With `false`, `Root=` / `Parent=` linkage is still applied and the local
  /// sampling strategy decides. It does not affect [runLambda], whose decision
  /// comes from the Lambda runtime, nor an explicit `run(sampled:)`.
  final bool trustUpstreamSampling;

  /// Called when a segment is dropped because the trace was **not sampled**
  /// (an intentional drop). Lets callers distinguish this from a transport
  /// failure ([onSendError]); both otherwise leave no trace. Must not throw.
  final void Function(Segment segment)? onSampledDrop;

  /// Called when sending a sampled segment fails (an **unintentional** drop —
  /// serialization error, or a sender that throws). When the tracer builds its
  /// own [UdpSender] (no `sender` argument), local transport failures it
  /// contains (resolve, bind, datagram send) are reported here too; UDP still
  /// cannot detect a daemon that is not listening. A sampled trace whose
  /// finalization fails before the send (sweep or document assembly) is
  /// reported here too, with the segment as opened (for [runLambda], its
  /// virtual segment). Fires at most once per
  /// send. The error is still swallowed so tracing never faults the app; this
  /// is the observability hook. Must not throw.
  final void Function(Segment segment, Object error)? onSendError;

  /// Called when the SDK contains a non-segment problem that would otherwise
  /// leave no signal, such as an oversized node being trimmed to fit a
  /// datagram. See [XRayDiagnostic] for the documented codes.
  ///
  /// The hook is synchronous and best-effort: it must not throw and should
  /// not be `async` (a late failure of an async closure is swallowed, not
  /// reported). A throw is ignored. It may fire once per request for a
  /// systematically broken adapter, so rate-limit inside the callback if that
  /// matters. While any tracer's hook is running, diagnostics raised on the
  /// same call stack (by this or any other tracer) are ignored. A custom
  /// sender that encodes outside its send call (in a different zone) will not
  /// report trimmed nodes. It does not receive send failures; those go to
  /// [onSendError].
  final void Function(XRayDiagnostic diagnostic)? onDiagnostic;

  /// How a recorded subsegment with no active trace context is handled.
  ///
  /// Mutable so tests (and runtime diagnostics) can toggle the policy without
  /// rebuilding the tracer — e.g. flip to [ContextMissingPolicy.runtimeError]
  /// to assert that a code path is always inside a [run] zone.
  ContextMissingPolicy contextMissingPolicy;
  final Sender _sender;
  final SamplingStrategy _sampling;

  /// Whether [isSampled] returns `true` (fail-open) when read outside a [run]
  /// zone. True for real tracers (so manually constructed segments are not
  /// silently dropped); false for the no-op (which never emits anyway).
  final bool _failOpen;

  /// Runs [fn] with [segment] as the active trace context.
  ///
  /// All `await`-ed calls inside [fn] inherit the zone and can call
  /// [currentSegment] to access the active segment.
  ///
  /// The sampling decision is made **once** at entry. A non-null [sampled]
  /// is used as-is and the sampling strategy is not called (use it to apply a
  /// decision you already have, such as an upstream `Sampled=` flag). When
  /// [sampled] is null (the default) the strategy decides, using [httpMethod]
  /// and [urlPath] (defaulting to `'UNKNOWN'`/`'/'`). The decision is stored
  /// in the zone so that every downstream subsegment header injection uses the
  /// same decision, and `closeSegment` consults it rather than re-evaluating.
  ///
  /// On completion (success or error) the segment is closed and sent if sampled.
  Future<T> run<T>(
    Segment segment,
    Future<T> Function() fn, {
    String httpMethod = 'UNKNOWN',
    String urlPath = '/',
    bool? sampled,
  }) {
    final decision = sampled ??
        _sampling.shouldSample(SamplingRequest(
          serviceName: serviceName,
          httpMethod: httpMethod,
          urlPath: urlPath,
        ));

    return _runZoned(
      segment,
      fn,
      sampled: decision,
      onComplete: (root) async {
        final closed = root.applyToSegment(segment);
        // A recorded response status (set by the server middleware) flags the
        // segment the same way client subsegments are flagged.
        final status = closed.http?.response?.status;
        await closeSegment(
            status == null ? closed : closed.applyStatus(status));
      },
    );
  }

  /// Traces [fn] as a complete segment named [name] — the one-call entry
  /// point. Creates the segment, runs [fn] inside the trace zone, then closes
  /// and (if sampled) sends it.
  ///
  /// Equivalent to `run(Segment.begin(...), fn)` without the segment
  /// bookkeeping. [fn] may return a value or a `Future`.
  ///
  /// To **continue an upstream distributed trace**, pass the incoming
  /// `X-Amzn-Trace-Id` header as [traceHeader]: its `Root=` becomes this
  /// segment's trace id and its `Parent=` the parent id, linking this service
  /// into the caller's trace. An unparseable or absent `Root=` starts a fresh
  /// trace.
  ///
  /// When [trustUpstreamSampling] is `true` (the default), the header's
  /// `Sampled=1` / `Sampled=0` decision is used as-is (even with an invalid
  /// `Root=`) and the sampling strategy is skipped; for `Sampled=?`, a missing
  /// or unrecognised flag, or no header, the strategy decides using
  /// [httpMethod] and [urlPath]. Public-facing services should construct the
  /// tracer with `trustUpstreamSampling: false` (see that field). [user] is
  /// recorded on the segment.
  ///
  /// There is no response here, so the decision is not echoed back to the
  /// caller (`handleTraced` does that for `Sampled=?`). To echo it yourself,
  /// read [isSampled] inside [fn] and build the response header from it.
  ///
  /// ```dart
  /// final result = await tracer.trace('checkout', () async {
  ///   // HTTP/AWS calls in here are traced as subsegments.
  ///   return submitOrder();
  /// });
  /// ```
  Future<T> trace<T>(
    String name,
    FutureOr<T> Function() fn, {
    String? traceHeader,
    String httpMethod = 'UNKNOWN',
    String urlPath = '/',
    String? user,
  }) {
    final upstream = traceHeader == null ? null : TraceId.tryParse(traceHeader);
    final upstreamSampled = trustUpstreamSampling && traceHeader != null
        ? TraceId.parseSampled(traceHeader)
        : null;
    final segment = Segment.begin(
      name: name,
      traceId: upstream ?? TraceId.generate(),
      parentId: traceHeader == null ? null : validParentId(traceHeader),
      user: user,
    );
    return run(
      segment,
      () async => await fn(),
      httpMethod: httpMethod,
      urlPath: urlPath,
      sampled: upstreamSampled,
    );
  }

  /// Runs [fn] in a Lambda environment where `provided:al2023` has already
  /// created the root `AWS::Lambda::Function` segment.
  ///
  /// Instead of emitting a competing top-level segment (which the X-Ray daemon
  /// silently drops), this method emits a single **independent subsegment
  /// document** whose `parent_id` is [lambdaParentId] — the ID of the
  /// auto-created function segment taken from the `Parent=` field of the
  /// `Lambda-Runtime-Trace-Id` header. If that document would exceed the
  /// 65507-byte UDP datagram cap, its children are split out into separate linked
  /// subsegment documents (see `encodeSubsegmentDocs`).
  ///
  /// All subsegments opened during [fn] (via [beginSubsegment] /
  /// [endSubsegment] / [failSubsegment]) are embedded inside the handler
  /// subsegment before it is sent, producing a trace like:
  ///
  /// ```
  /// AWS::Lambda (facade)  [auto]
  ///   AWS::Lambda::Function  [auto, id = lambdaParentId]
  ///     <name>  [our handler subsegment]
  ///       validation
  ///       some-downstream-host
  /// ```
  ///
  /// [traceId]        — parsed from `Root=` in the Lambda trace header.
  /// [lambdaParentId] — parsed from `Parent=` in the Lambda trace header.
  /// [name]           — label for the handler subsegment in the service map.
  /// [sampled]        — parsed from `Sampled=` in the Lambda trace header.
  Future<T> runLambda<T>(
    TraceId traceId,
    String lambdaParentId,
    String name,
    Future<T> Function() fn, {
    bool sampled = true,
  }) {
    // A virtual segment is stored in the zone so that [currentSegment] is
    // non-null and [XRayHttpClient] can read the correct traceId for outbound
    // `X-Amzn-Trace-Id` header injection.  Its auto-generated id becomes the
    // handler subsegment's id.
    final virtualSegment = Segment.begin(
      name: name,
      traceId: traceId,
      parentId: lambdaParentId,
    );

    return _runZoned(
      virtualSegment,
      fn,
      sampled: sampled,
      onComplete: (root) async {
        if (!sampled) {
          safeNotify(() => onSampledDrop?.call(virtualSegment));
          return;
        }
        // Same containment + observability contract as closeSegment: never
        // fault the invocation, but surface the unintentional drop. Encoding
        // is inside the guard so an unencodable document (e.g. a cyclic map)
        // is reported rather than silently lost.
        await _sendReported(virtualSegment, () {
          final sub = root.toSubsegment();
          // Split like encode() so an oversized handler doc stays within the
          // 65507-byte UDP datagram cap; the root's `namespace` is dropped.
          final packets = encodeSubsegmentDocs(
            sub,
            lambdaParentId,
            traceId.toString(),
            json: sub.toJson()..remove('namespace'),
          );
          return _sender.sendPackets(packets);
        });
      },
    );
  }

  /// Shared zone scaffolding for [run] and [runLambda].
  ///
  /// Stores [segment], a fresh root [TraceScope] (the accumulator for nested
  /// subsegments, annotations, and metadata), and [sampled] in a new zone, runs
  /// [fn], then calls [onComplete] with the root scope in a `finally` block so
  /// the span is always closed and delivered. An uncaught error from [fn] is
  /// recorded as a fault on the root before it propagates.
  ///
  /// After finalization the root is marked closed even if [onComplete] never
  /// serialized it (an unsampled [runLambda], or a failure before assembly);
  /// otherwise it would stay open and later writes would be silently kept
  /// instead of dropped and reported as `late_write`.
  Future<T> _runZoned<T>(
    Segment segment,
    Future<T> Function() fn, {
    required bool sampled,
    required Future<void> Function(TraceScope root) onComplete,
  }) {
    final root = TraceScope.root(
      id: segment.id,
      name: segment.name,
      namespace: segment.namespace ?? 'local',
      startTime: segment.startTime,
    );
    final state = TraceState(
      root,
      onLateWrite: (message) =>
          deliverDiagnostic(onDiagnostic, 'late_write', message),
    );
    return runZoned(
      () async {
        try {
          return await fn();
        } catch (e) {
          root.recordUncaught(e);
          rethrow;
        } finally {
          // Finalization must never fault or mask the traced operation: a
          // throw from this `finally` would supersede fn's return value or its
          // original exception, so nothing escapes it. Anything caught
          // below happened before the send (sweep, segment or subsegment
          // assembly), because closeSegment and `_sendReported` contain and
          // report their own send and encode failures (neither rethrows). A sampled trace is lost in that case, so
          // it is reported to onSendError once; an unsampled one would have
          // been dropped anyway and is not.
          try {
            // Close any span whose body stream was never drained (so its
            // close never fired) and attach it to its parent before
            // serialization — otherwise it would be silently dropped. Runs
            // inside this containment so a sweep throw can never escape.
            state.sweep();
            final fault = Zone.current[_finalizationFaultKey];
            if (fault != null) throw fault;
            await onComplete(root);
          } catch (e) {
            if (sampled) _SendReport(segment, onSendError).notify(e);
          } finally {
            // The trace is over even when its document was never built
            // (unsampled Lambda, or a failure before assembly), so any later
            // write is dropped and reported as late.
            root.markClosed();
          }
        }
      },
      zoneValues: {
        _zoneKey: segment,
        _stateKey: state,
        _currentScopeKey: root,
        _sampledKey: sampled,
        _ownerKey: this,
      },
    );
  }

  /// The segment active in the current [Zone], or `null` if none.
  ///
  /// This getter is side-effect free. A `null` result is the normal
  /// "no active trace" signal — the traced HTTP clients use it to pass a
  /// request through untraced when called outside a [run] zone — so it never
  /// logs or throws. The [contextMissingPolicy] is applied where trace data
  /// would actually be lost; see [endSubsegment] / [failSubsegment].
  Segment? get currentSegment => Zone.current[_zoneKey] as Segment?;

  /// The [TraceId] of the active segment, or `null` if no trace is active.
  ///
  /// Convenience inside a [run] or [runLambda] callback so callers can write
  /// `tracer.currentTraceId` instead of `tracer.currentSegment?.traceId`.
  TraceId? get currentTraceId => currentSegment?.traceId;

  /// Applies [contextMissingPolicy] when a subsegment is recorded but there is
  /// no active trace in the current zone to attach it to (so the data would be
  /// silently dropped).
  void _handleContextMissing() {
    const message = 'AWS X-Ray context is missing in the current zone; '
        'subsegment data was dropped. Wrap the work in XRayTracer.run().';
    switch (contextMissingPolicy) {
      case ContextMissingPolicy.ignore:
        return;
      case ContextMissingPolicy.logError:
        stderr.writeln('X-Ray context missing: $message');
        return;
      case ContextMissingPolicy.runtimeError:
        throw StateError(message);
    }
  }

  /// The scope currently being traced — the root (segment) or the innermost
  /// open [captureAsync] scope. `null` outside any [run] zone.
  TraceScope? get _currentScope =>
      Zone.current[_currentScopeKey] as TraceScope?;

  /// Runs [body] as a nested subsegment named [name], correctly parented under
  /// whatever scope is active, and closes it when [body] completes.
  ///
  /// Unlike [beginSubsegment]/[endSubsegment] (which produce flat, sibling
  /// subsegments), this nests: any subsegment opened inside [body] — manually
  /// or by an auto-instrumented HTTP/AWS client — becomes a *child* of this
  /// one. The scope is bound to a forked [Zone], so concurrent `captureAsync`
  /// calls stay independent (no cross-talk between parallel branches).
  ///
  /// The [TraceContext] passed to [body] lets you [TraceContext.annotate],
  /// [TraceContext.addMetadata], or mark [TraceContext.setError] /
  /// [TraceContext.setFault] on this subsegment. An uncaught error from [body]
  /// is recorded as a fault and rethrown.
  ///
  /// ```dart
  /// await tracer.captureAsync('process-order', (span) async {
  ///   span.annotate('orderId', id);
  ///   await ddb.putItem(...);   // nested under 'process-order'
  /// });
  /// ```
  ///
  /// Called outside a [run] zone, [body] runs untraced (fail-open) with a
  /// no-op context.
  Future<T> captureAsync<T>(
    String name,
    Future<T> Function(TraceContext span) body, {
    String namespace = 'local',
  }) {
    final parent = _currentScope;
    if (parent == null) {
      _handleContextMissing();
      return body(const NoopTraceContext());
    }
    final state = Zone.current[_stateKey] as TraceState?;
    final scope = TraceScope.child(
      name: name,
      namespace: namespace,
      parent: parent,
    );
    return runZoned(
      () async {
        try {
          return await body(scope);
        } catch (e) {
          scope.recordUncaught(e);
          rethrow;
        } finally {
          state?.sweep(parent: scope);
          parent.addChild(scope.toSubsegment());
        }
      },
      zoneValues: {_currentScopeKey: scope},
    );
  }

  /// Adds an indexed annotation to the entity currently being traced (the
  /// active [captureAsync] subsegment, or the segment itself).
  ///
  /// X-Ray restricts annotation **keys** to `[A-Za-z0-9_]` and **values** to
  /// the scalars `String` / `bool` / `int` / `double`. Invalid input is
  /// sanitized, not rejected: bad key characters become `_` and a non-scalar
  /// value is coerced to its `toString()`. Use [addMetadata] for structured or
  /// non-scalar data.
  void annotate(String key, Object value) {
    final scope = _currentScope;
    if (scope == null) {
      _handleContextMissing();
      return;
    }
    scope.annotate(key, value);
  }

  /// Adds every entry of [annotations] to the entity currently being traced.
  ///
  /// A bulk form of [annotate] (same key/value sanitization rules). The context
  /// is resolved once: if there is no active trace, the whole batch is dropped
  /// and [contextMissingPolicy] is applied a single time.
  void annotateAll(Map<String, Object> annotations) {
    final scope = _currentScope;
    if (scope == null) {
      _handleContextMissing();
      return;
    }
    annotations.forEach(scope.annotate);
  }

  /// Adds non-indexed metadata to the entity currently being traced.
  ///
  /// Metadata is not indexed (not searchable via filter expressions) and is not
  /// validated: [value] may be any JSON-serializable object. Avoid the `AWS.`
  /// namespace prefix, which X-Ray reserves for its own use.
  void addMetadata(String key, Object value, {String namespace = 'default'}) {
    final scope = _currentScope;
    if (scope == null) {
      _handleContextMissing();
      return;
    }
    scope.addMetadata(key, value, namespace: namespace);
  }

  /// Opens a subsegment to be closed with [endSubsegment] or [failSubsegment].
  ///
  /// The subsegment is parented under whatever scope is active when this is
  /// called (the segment root, or an enclosing [captureAsync]); the link is
  /// captured now so close can happen later, in a different zone (e.g. after an
  /// HTTP response body is consumed). For nesting work *inside* a subsegment,
  /// prefer [captureAsync].
  Subsegment beginSubsegment(String name, {String namespace = 'local'}) {
    final sub = Subsegment.begin(name: name, namespace: namespace);
    final state = Zone.current[_stateKey] as TraceState?;
    final parent = _currentScope;
    // A begin under an already-closed scope is not registered (it would never
    // be swept); its end still attaches to that scope and reports a late write.
    if (state != null && parent != null && !parent.isClosed) {
      state.register(sub, parent);
    }
    return sub;
  }

  /// Refreshes the pending document for an already-begun subsegment.
  ///
  /// **Internal — called by the SDK's own traced HTTP clients.** Because a
  /// subsegment is immutable, the clients build an enriched copy (status, aws
  /// data, cause) *after* [beginSubsegment]. They register that copy here so a
  /// span swept at finalization (its body never drained) carries the data the
  /// client knew rather than the bare open subsegment. If [sub] is no longer
  /// pending (already attached, or no active trace) this is a no-op.
  void updatePending(Subsegment sub) {
    (Zone.current[_stateKey] as TraceState?)?.refresh(sub);
  }

  /// Closes [sub] and attaches it to its parent scope.
  void endSubsegment(Subsegment sub) => _attachSubsegment(sub.close());

  /// Closes [sub] as faulted and attaches it to its parent scope.
  void failSubsegment(Subsegment sub, Object error) =>
      _attachSubsegment(sub.withFault(error).close());

  void _attachSubsegment(Subsegment sub) {
    final state = Zone.current[_stateKey] as TraceState?;
    if (state == null) {
      _handleContextMissing();
      return;
    }
    state.attach(sub, fallback: _currentScope);
  }

  /// Records HTTP request/response data on the **root segment** of the current
  /// trace (not on any nested [captureAsync] scope).
  ///
  /// Intended for the server middleware, which knows the incoming request and
  /// outgoing response. Folded onto the segment when it is finalized. A no-op
  /// outside a [run] zone.
  void recordSegmentHttp(HttpData http) {
    final state = Zone.current[_stateKey] as TraceState?;
    if (state == null) {
      _handleContextMissing();
      return;
    }
    state.root.setHttp(http);
  }

  /// Whether the current zone's trace is being sampled.
  ///
  /// Inside a [run] zone this returns the decision made at entry. Outside any
  /// zone it falls back to [_failOpen]: a real tracer fails **open** (`true`)
  /// so manually constructed segments are not silently dropped, while the no-op
  /// tracer fails **closed** (`false`) so it never advertises `Sampled=1` for a
  /// segment it will never emit.
  bool get isSampled => (Zone.current[_sampledKey] as bool?) ?? _failOpen;

  /// Serializes and sends [segment] if the current zone's sampling decision
  /// is `true`.
  ///
  /// The decision was made at [run] entry and stored in the zone. Calling this
  /// outside a [run] zone always sends (fail-open).
  ///
  /// A transport or serialization failure is swallowed — finalizing a segment
  /// (whether via [run] or a direct call) must never fault the application.
  Future<void> closeSegment(Segment segment) async {
    if (!isSampled) {
      safeNotify(() => onSampledDrop?.call(segment));
      return;
    }
    await _sendReported(segment, () => _sender.send(segment));
  }

  /// Runs [send] with failures contained and reported to [onSendError] at most
  /// once for [segment].
  ///
  /// A thrown error is reported here. A transport failure that the
  /// tracer-built [UdpSender] contains itself reaches [_reportTransportError]
  /// through the zone value set below, which reports to the same
  /// [_SendReport], so one send never fires the hook twice.
  Future<void> _sendReported(
    Segment segment,
    Future<void> Function() send,
  ) async {
    final report = _SendReport(segment, onSendError);
    try {
      await runZoned(send, zoneValues: {
        _sendReportKey: report,
        trimReportKey: _reportTrim,
      });
    } catch (e) {
      // Intentionally ignored — tracing must never break the application — but
      // surfaced via the observability hook so an unintentional drop is not
      // indistinguishable from a sampled-out one.
      report.notify(e);
    }
  }

  /// Reports an encoder trim (see `trimReportKey`) as a `node_trimmed`
  /// diagnostic.
  void _reportTrim(String name, int replaced, bool bare) => reportDiagnostic(
        this,
        'node_trimmed',
        bare
            ? 'node "$name" was too large for one datagram and was reduced to '
                'a bare node'
            : 'node "$name" was too large for one datagram; $replaced '
                'metadata value(s) replaced with a size marker',
      );

  /// `onError` for the tracer-built [UdpSender]: routes a contained transport
  /// failure to the [_SendReport] of the send in progress, if any. Static so
  /// it can sit in the constructor initializer.
  static void _reportTransportError(Object error) =>
      (Zone.current[_sendReportKey] as _SendReport?)?.notify(error);

  /// Creates a new segment with a fresh trace ID.
  Segment beginSegment({String? parentId, String? user}) => Segment.begin(
        name: serviceName,
        traceId: TraceId.generate(),
        parentId: parentId,
        user: user,
      );

  /// Closes the underlying [Sender]. A transport failure during shutdown is
  /// swallowed — closing the tracer must never throw from the transport.
  Future<void> close() async {
    try {
      await _sender.close();
    } catch (_) {
      // Intentionally ignored — tracing must never break the application.
    }
  }
}
