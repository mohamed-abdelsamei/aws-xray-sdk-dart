import '../models/annotation.dart';
import '../models/http_data.dart';
import '../models/segment.dart';
import '../models/subsegment.dart';
import '../utils.dart';

/// A live handle to the entity (segment or subsegment) currently being traced.
///
/// Passed to the callback of [XRayTracer.captureAsync] and used by
/// [XRayTracer.annotate] / [XRayTracer.addMetadata] so that mutations apply to
/// the *active* entity. Because the underlying X-Ray models are immutable, you
/// cannot mutate a [Subsegment] in place; this handle records changes that are
/// folded into the immutable document when the scope closes.
abstract interface class TraceContext {
  /// Adds an indexed [annotation](https://docs.aws.amazon.com/xray/latest/devguide/xray-api-segmentdocuments.html#api-segmentdocuments-fields)
  /// — searchable in the X-Ray console via filter expressions.
  ///
  /// X-Ray restricts annotation **keys** to `[A-Za-z0-9_]` and **values** to
  /// the scalar types `String` / `bool` / `int` / `double`. Input that violates
  /// these is sanitized rather than rejected: invalid key characters become
  /// `_`, and a non-scalar value is coerced to its `toString()` — a malformed
  /// annotation never throws or drops the trace.
  void annotate(String key, Object value);

  /// Adds non-indexed [metadata](https://docs.aws.amazon.com/xray/latest/devguide/xray-api-segmentdocuments.html#api-segmentdocuments-fields)
  /// under [namespace] (default `'default'`).
  ///
  /// Unlike [annotate], metadata is not indexed and is **not** validated:
  /// [value] may be any JSON-serializable object (maps, lists, nested values).
  /// Avoid the `AWS.`-prefixed namespace, which X-Ray reserves for its own use.
  void addMetadata(String key, Object value, {String namespace = 'default'});

  /// Marks this entity as an `error` (4xx-class) and records [error] as the cause.
  void setError(Object error);

  /// Marks this entity as a `fault` (5xx-class) and records [error] as the cause.
  void setFault(Object error);
}

/// Mutable runtime accumulator for one open trace entity — the root (segment)
/// or a subsegment opened via [XRayTracer.captureAsync].
///
/// Children, annotations, metadata, and fault state accumulate here while the
/// scope is open, then [toSubsegment] / [applyToSegment] serialize them onto
/// the immutable X-Ray document when the scope closes. Internal — only the
/// tracer constructs these.
///
/// A scope is serialized exactly once; after that it is closed. A write that
/// arrives later (an un-awaited `captureAsync`, a [TraceContext] kept past its
/// block, a tracer call from a zone whose trace already finalized) cannot
/// reach the already-built document, so it is dropped. The first such write
/// per scope is reported as a `late_write` diagnostic through the reporter of
/// the scope's [TraceState]. That reporter belongs to the tracer that owns the
/// scope's own trace, not to whatever trace is active in the zone at the time
/// of the write: a leaked span written inside a later trace owned by another
/// tracer still reports to the owner of the trace it came from.
final class TraceScope implements TraceContext {
  TraceScope._({
    required this.id,
    required this.name,
    required this.namespace,
    required this.startTime,
    required this.parent,
  });

  /// The root scope mirroring the active [Segment]; uses the segment's id and
  /// start time so header injection and timing stay consistent.
  factory TraceScope.root({
    required String id,
    required String name,
    required String namespace,
    required double startTime,
  }) =>
      TraceScope._(
        id: id,
        name: name,
        namespace: namespace,
        startTime: startTime,
        parent: null,
      );

  /// A nested scope under [parent], with a fresh id and start time.
  factory TraceScope.child({
    required String name,
    required String namespace,
    required TraceScope parent,
  }) =>
      TraceScope._(
        id: randomHex(16),
        name: name,
        namespace: namespace,
        startTime: nowSeconds(),
        parent: parent,
      ).._state = parent._state;

  final String id;
  final String name;
  final String namespace;
  final double startTime;
  final TraceScope? parent;

  final List<Subsegment> _children = [];
  final Map<String, Object> _annotations = {};
  final Map<String, Map<String, Object>> _metadata = {};
  bool _fault = false;
  bool _error = false;
  Object? _errorObject;
  HttpData? _http;

  // The trace this scope belongs to: set on the root by [TraceState], copied
  // to each child at construction. Carries the late-write reporter.
  TraceState? _state;

  bool _closed = false;
  bool _lateWriteReported = false;

  /// Whether this scope was already serialized (or its trace finalized).
  bool get isClosed => _closed;

  /// Marks this scope closed without serializing it, for a trace that
  /// finalized without building its document (unsampled, or a failure before
  /// assembly). Idempotent.
  void markClosed() => _closed = true;

  /// Handles a write that reached this scope after it closed: the write is
  /// dropped by the caller, and only the first late write on this scope is
  /// reported. [what] describes it; it is built only on this closed path, so
  /// open-scope writes allocate nothing extra.
  void _lateWrite(String Function() what) {
    if (_lateWriteReported) return;
    _lateWriteReported = true;
    _state?._reportLateWrite("X-Ray dropped ${what()} on '$name': written "
        'after the entity was serialized; keep trace writes inside the traced '
        'block (await captureAsync).');
  }

  /// Adds the closed [sub] as a child. Returns `false` (and drops it) if this
  /// scope is already closed.
  bool addChild(Subsegment sub) {
    if (_closed) {
      _lateWrite(() => "child subsegment '${sub.name}'");
      return false;
    }
    _children.add(sub);
    return true;
  }

  /// Children ordered by start time, so concurrent `captureAsync` spans that
  /// close (and are appended) out of order still render as a chronological
  /// timeline. Insertion order breaks ties (a stable sort via index decoration),
  /// so siblings that started in the same instant keep their original order.
  List<Subsegment> get _orderedChildren {
    final indexed = [
      for (var i = 0; i < _children.length; i++) (i, _children[i]),
    ];
    indexed.sort((a, b) {
      final byStart = a.$2.startTime.compareTo(b.$2.startTime);
      return byStart != 0 ? byStart : a.$1.compareTo(b.$1);
    });
    return [for (final e in indexed) e.$2];
  }

  /// Records HTTP request/response data for this scope. Folded onto the
  /// serialized entity by both [applyToSegment] (the `run` path) and
  /// [toSubsegment] (the `runLambda` path). Currently set only on the root by
  /// the server middleware.
  void setHttp(HttpData http) {
    if (_closed) return _lateWrite(() => 'HTTP data');
    _http = http;
  }

  @override
  void annotate(String key, Object value) {
    if (_closed) return _lateWrite(() => "annotation '$key'");
    _annotations[sanitizeAnnotationKey(key)] = coerceAnnotationValue(value);
  }

  @override
  void addMetadata(String key, Object value, {String namespace = 'default'}) {
    if (_closed) return _lateWrite(() => "metadata '$key'");
    (_metadata[namespace] ??= {})[key] = value;
  }

  @override
  void setError(Object error) {
    if (_closed) return _lateWrite(() => 'error');
    _error = true;
    _errorObject = error;
  }

  @override
  void setFault(Object error) {
    if (_closed) return _lateWrite(() => 'fault');
    _fault = true;
    _errorObject = error;
  }

  // Closes the scope for serialization; serializing twice is a bug.
  void _close() {
    assert(!_closed, "TraceScope '$name' serialized twice");
    _closed = true;
  }

  /// Records an uncaught error from the captured body as a fault, without
  /// overriding an explicit [setError] / [setFault] already made.
  void recordUncaught(Object error) {
    if (!_fault && !_error) _fault = true;
    _errorObject ??= error;
  }

  /// Materializes this scope as a closed, immutable [Subsegment].
  Subsegment toSubsegment() {
    _close();
    var sub = Subsegment.open(
      id: id,
      name: name,
      namespace: namespace,
      startTime: startTime,
    );
    for (final child in _orderedChildren) {
      sub = sub.addChild(child);
    }
    if (_http != null) sub = sub.withHttp(_http!);
    _annotations.forEach((k, v) => sub = sub.annotate(k, v));
    _metadata.forEach((ns, kv) {
      kv.forEach((k, v) => sub = sub.addMetadata(k, v, namespace: ns));
    });
    if (_fault) {
      sub = sub.withFault(_errorObject);
    } else if (_error) {
      sub = sub.withError(_errorObject);
    }
    return sub.close();
  }

  /// Folds this root scope's accumulated state onto [segment] and closes it.
  Segment applyToSegment(Segment segment) {
    _close();
    var s = segment.close();
    if (_http != null) s = s.withHttp(_http!);
    _annotations.forEach((k, v) => s = s.annotate(k, v));
    _metadata.forEach((ns, kv) {
      kv.forEach((k, v) => s = s.addMetadata(k, v, namespace: ns));
    });
    for (final child in _orderedChildren) {
      s = s.addSubsegment(child);
    }
    if (_fault) {
      s = s.withFault(_errorObject);
    } else if (_error) {
      s = s.withError(_errorObject);
    }
    return s;
  }
}

/// Per-trace mutable state stored once in the run zone and inherited by every
/// nested (captured) zone.
///
/// Holds the [root] scope and a registry mapping an open subsegment's id to its
/// parent scope and latest-known open [Subsegment] — so [XRayTracer.endSubsegment]
/// can attach it to the correct parent even when begin and end happen in
/// different zones (e.g. an HTTP response stream consumed after the request
/// returned), and so [sweep] can emit a best-effort document for any span whose
/// close never fired.
///
/// Also holds the late-write reporter shared by every scope of the trace (see
/// [TraceScope]). It reports to this trace's owner, regardless of which zone
/// the late write happens in.
final class TraceState {
  TraceState(this.root, {void Function(String message)? onLateWrite})
      : _onLateWrite = onLateWrite {
    root._state = this;
  }

  final TraceScope root;

  final void Function(String message)? _onLateWrite;

  void _reportLateWrite(String message) => _onLateWrite?.call(message);

  /// Open subsegments awaiting close, keyed by id. Each entry carries the
  /// [parent] scope to attach under and the latest [sub] document the tracer
  /// knows about (refreshed via [XRayTracer.updatePending] as the HTTP clients
  /// enrich it). [XRayTracer.endSubsegment] removes the entry on a normal
  /// close, so anything still here when its parent scope closes never closed.
  final Map<String, ({TraceScope parent, Subsegment sub})> _pending = {};

  /// Subsegment ids already attached or swept. Used to make a second close a
  /// no-op, including a late body-stream close after an incomplete sweep.
  final Set<String> _closedIds = {};

  /// Registers the just-begun [sub] as pending under [parent], clearing any
  /// stale closed marker for its id.
  void register(Subsegment sub, TraceScope parent) {
    _closedIds.remove(sub.id);
    _pending[sub.id] = (parent: parent, sub: sub);
  }

  /// Replaces the pending document for [sub] with this enriched copy, keeping
  /// its parent. A no-op if [sub] is not pending.
  void refresh(Subsegment sub) {
    final entry = _pending[sub.id];
    if (entry != null) _pending[sub.id] = (parent: entry.parent, sub: sub);
  }

  /// Attaches the closed [sub] to the parent it was registered under, or to
  /// [fallback] (then [root]) if it was never registered. Returns `false`
  /// without attaching, and without reporting anything, if [sub] was already
  /// attached or swept (a late body-stream close after an incomplete sweep is
  /// expected, not a bug). Also returns `false` if the parent scope was already
  /// serialized; that write is dropped and reported as a late write by the
  /// parent scope.
  bool attach(Subsegment sub, {TraceScope? fallback}) {
    if (_closedIds.contains(sub.id)) return false;
    final parent = _pending.remove(sub.id)?.parent ?? fallback ?? root;
    _closedIds.add(sub.id);
    return parent.addChild(sub);
  }

  /// Closes and attaches still-open spans before their parent scope is frozen.
  ///
  /// A subsegment whose body stream was never drained (HEAD, 204/304, a
  /// status-only early return, or an exception before the body is read) never
  /// reaches [XRayTracer.endSubsegment], so its [endSubsegment]-on-close removal
  /// never happens and it lingers here. Without this sweep the parent scope
  /// would serialize without it — a silently dropped span. Each remaining entry
  /// is closed, flagged `metadata.xray.incomplete = true`, and attached to its
  /// parent. Entries are by definition genuinely open (the normal close path
  /// removes them), so this never double-closes.
  void sweep({TraceScope? parent}) {
    final keys = [
      for (final entry in _pending.entries)
        if (parent == null || identical(entry.value.parent, parent)) entry.key,
    ];
    for (final key in keys) {
      final entry = _pending.remove(key);
      if (entry == null || _closedIds.contains(key)) continue;
      final sub = entry.sub.addMetadata('incomplete', true, namespace: 'xray');
      entry.parent.addChild(sub.close());
      _closedIds.add(key);
    }
  }
}

/// A no-op [TraceContext] handed to [XRayTracer.captureAsync] when there is no
/// active trace, so the body still runs (fail-open) without recording anything.
final class NoopTraceContext implements TraceContext {
  const NoopTraceContext();

  @override
  void annotate(String key, Object value) {}
  @override
  void addMetadata(String key, Object value, {String namespace = 'default'}) {}
  @override
  void setError(Object error) {}
  @override
  void setFault(Object error) {}
}
