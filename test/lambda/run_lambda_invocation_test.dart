import 'dart:convert';
import 'dart:io';

import 'package:aws_xray_sdk/aws_xray_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

/// Returns a fixed decision and counts how often it is consulted.
class _CountingSampler implements SamplingStrategy {
  _CountingSampler(this.decision);

  final bool decision;
  int calls = 0;

  @override
  bool shouldSample(SamplingRequest request) {
    calls++;
    return decision;
  }
}

/// A fake runtime client that returns [_header] as `Lambda-Runtime-Trace-Id`,
/// mimicking the Runtime API `/invocation/next` response.
class _FakeRuntimeClient extends http.BaseClient {
  _FakeRuntimeClient(this._header);
  final String _header;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(
        Stream.value(utf8.encode('{}')),
        200,
        headers: {'lambda-runtime-trace-id': _header},
      );
}

/// Records every write; any other [Stdout] member is a no-op.
class _CapturingStdout implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? obj) => buffer.write(obj);

  @override
  void writeln([Object? obj = '']) => buffer.writeln(obj);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      buffer.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => buffer.writeCharCode(charCode);

  @override
  void add(List<int> data) => buffer.write(utf8.decode(data));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

const _root = '1-5759e988-bd862e3fe1be46a994272793';
const _validParent = '53995c3f42cd8ad8';

void main() {
  tearDown(XRay.reset);

  late InMemorySender sender;
  late List<XRayDiagnostic> diagnostics;

  setUp(() {
    sender = InMemorySender();
    diagnostics = [];
  });

  XRayTracer tracerWith(SamplingStrategy sampler, {bool withHook = true}) =>
      XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: sampler,
        onDiagnostic: withHook ? diagnostics.add : null,
      );

  // Runs one invocation; when [header] is non-null the fake runtime poll
  // captures it first, otherwise the capture never sees a header.
  Future<T> invoke<T>(
    LambdaTraceCapture capture,
    XRayTracer tracer,
    T Function() fn, {
    bool poll = true,
  }) =>
      capture.run(() async {
        if (poll) {
          await http.get(Uri.parse('http://localhost/invocation/next'));
        }
        return XRay.runLambdaInvocation(capture, 'my-fn', fn, tracer: tracer);
      });

  LambdaTraceCapture captureFor(String header) =>
      LambdaTraceCapture(innerFactory: () => _FakeRuntimeClient(header));

  Iterable<XRayDiagnostic> missing() =>
      diagnostics.where((d) => d.code == 'lambda_context_missing');

  test(
      'no captured header: one diagnostic, fresh top-level segment, sampler '
      'decides once', () async {
    final sampler = _CountingSampler(true);
    final tracer = tracerWith(sampler);

    final result = await XRay.runLambdaInvocation(
      LambdaTraceCapture(),
      'my-fn',
      () => 42,
      tracer: tracer,
    );

    expect(result, 42);
    expect(missing(), hasLength(1));
    expect(sampler.calls, 1);
    expect(sender.packets, isEmpty);
    final seg = sender.segments.single.toJson();
    expect(seg['origin'], 'AWS::Lambda::Function');
    expect(seg.containsKey('parent_id'), isFalse);
    expect(TraceId.tryParse('Root=${seg['trace_id']}'), isNotNull);
  });

  test(
      'invalid Parent with a valid Root: diagnostic once, trace id is not '
      'the header Root', () async {
    final tracer = tracerWith(_CountingSampler(true));
    final capture = captureFor('Root=$_root;Parent=xyz;Sampled=1');

    await invoke(capture, tracer, () => 1);

    expect(missing(), hasLength(1));
    expect(sender.packets, isEmpty,
        reason: 'no subsegment document may be parented to a bogus id');
    final seg = sender.segments.single.toJson();
    expect(seg['trace_id'], isNot(_root));
    expect(seg.containsKey('parent_id'), isFalse);
  });

  group('invalid Parent honours the header Sampled flag', () {
    test('Sampled=0: nothing sent, sampler not consulted', () async {
      final sampler = _CountingSampler(true);
      final tracer = tracerWith(sampler);
      final capture = captureFor('Root=$_root;Parent=xyz;Sampled=0');

      await invoke(capture, tracer, () => 1);

      expect(sampler.calls, 0);
      expect(sender.segments, isEmpty);
      expect(sender.packets, isEmpty);
    });

    test('Sampled=1 with a sampler returning false: segment sent', () async {
      final sampler = _CountingSampler(false);
      final tracer = tracerWith(sampler);
      final capture = captureFor('Root=$_root;Parent=xyz;Sampled=1');

      await invoke(capture, tracer, () => 1);

      expect(sampler.calls, 0);
      expect(sender.segments, hasLength(1));
    });
  });

  test('valid header: runLambda path, no diagnostic', () async {
    final sampler = _CountingSampler(true);
    final tracer = tracerWith(sampler);
    final capture = captureFor('Root=$_root;Parent=$_validParent;Sampled=1');

    final result = await invoke(capture, tracer, () => 7);

    expect(result, 7);
    expect(diagnostics, isEmpty);
    expect(sampler.calls, 0);
    expect(sender.segments, isEmpty);
    final raw = utf8.decode(sender.packets.single);
    final doc = jsonDecode(raw.substring(raw.indexOf('\n') + 1))
        as Map<String, Object?>;
    expect(doc['type'], 'subsegment');
    expect(doc['trace_id'], _root);
    expect(doc['parent_id'], _validParent);
  });

  test('no onDiagnostic hook: nothing on stderr, result unchanged', () async {
    final tracer = tracerWith(_CountingSampler(true), withHook: false);
    final err = _CapturingStdout();

    final result = await IOOverrides.runZoned(
      () => XRay.runLambdaInvocation(
        LambdaTraceCapture(),
        'my-fn',
        () => 'handled',
        tracer: tracer,
      ),
      stderr: () => err,
    );

    expect(result, 'handled');
    expect(err.buffer.toString(), isEmpty);
    expect(sender.segments, hasLength(1));
  });

  test('three invocations on one capture report the diagnostic once', () async {
    final tracer = tracerWith(_CountingSampler(true));
    final capture = LambdaTraceCapture();

    for (var i = 0; i < 3; i++) {
      await invoke(capture, tracer, () => i, poll: false);
    }

    expect(missing(), hasLength(1));
    expect(sender.segments, hasLength(3));
  });
}
