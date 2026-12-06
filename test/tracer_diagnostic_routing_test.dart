import 'dart:async';

import 'package:aws_xray_sdk/aws_xray_sdk.dart';
// ignore: implementation_imports
import 'package:aws_xray_sdk/src/tracer.dart' show reportDiagnostic;
// ignore: implementation_imports
import 'package:aws_xray_sdk/src/wrappers/xray_interceptor.dart';
import 'package:test/test.dart';

SmithyResponseAdapter<String> _okRes(String _) => (
      statusCode: 200,
      contentLength: null,
      requestId: null,
      region: null,
      errorCode: null,
    );

void main() {
  late InMemorySender senderA;
  late InMemorySender senderB;
  late List<XRayDiagnostic> gotA;
  late List<XRayDiagnostic> gotB;
  late XRayTracer a;
  late XRayTracer b;

  setUp(() {
    senderA = InMemorySender();
    senderB = InMemorySender();
    gotA = [];
    gotB = [];
    a = XRayTracer(
      serviceName: 'a',
      sender: senderA,
      sampling: FixedRateSampler(1.0),
      onDiagnostic: gotA.add,
    );
    b = XRayTracer(
      serviceName: 'b',
      sender: senderB,
      sampling: FixedRateSampler(1.0),
      onDiagnostic: gotB.add,
    );
  });

  // A Smithy-style send pinned to tracer A whose request adapter throws.
  Future<String> Function(String) brokenSendPinnedToA() =>
      XRayInterceptor<String, String>(
        tracer: a,
        namespace: 'aws',
        extractor: (op, _) => AwsData(operation: op),
        requestAdapter: (_) => throw StateError('adapter'),
        responseAdapter: _okRes,
      ).wrap((r) async => 'ok:$r');

  group('diagnostic routing', () {
    test('a client pinned to A reports to B when called inside B\'s trace',
        () async {
      final send = brokenSendPinnedToA();
      final r = await b.trace('op', () => send('req'));
      expect(r, 'ok:req');
      expect(gotA, isEmpty);
      expect(gotB, hasLength(1));
      expect(gotB.single.code, 'adapter_failed');
      expect(senderB.segments, hasLength(1));
      expect(senderA.segments, isEmpty);
    });

    test('the same client outside any trace passes through silently', () async {
      final send = brokenSendPinnedToA();
      expect(await send('req'), 'ok:req');
      expect(gotA, isEmpty);
      expect(gotB, isEmpty);
    });

    test('a diagnostic raised inside B\'s trace reaches B, not the given one',
        () async {
      await b.trace('op', () async {
        reportDiagnostic(a, 'lambda_context_missing', 'inside');
      });
      expect(gotA, isEmpty);
      expect(gotB.single.code, 'lambda_context_missing');
    });

    test('a diagnostic raised inside a nested capture still reaches B',
        () async {
      await b.trace('op', () async {
        await b.captureAsync('child', (_) async {
          reportDiagnostic(a, 'adapter_failed', 'nested');
        });
      });
      expect(gotA, isEmpty);
      expect(gotB, hasLength(1));
    });

    test('a diagnostic raised outside any trace reaches the given tracer', () {
      reportDiagnostic(a, 'adapter_failed', 'outside');
      expect(gotA.single.message, 'outside');
      expect(gotB, isEmpty);
    });

    test('a diagnostic raised after B\'s trace ends reaches the given tracer',
        () async {
      await b.trace('op', () async {});
      reportDiagnostic(a, 'adapter_failed', 'after');
      expect(gotA, hasLength(1));
      expect(gotB, isEmpty);
    });

    test('inside B\'s runLambda the diagnostic reaches B', () async {
      await b.runLambda(TraceId.generate(), '53995c3f42cd8ad8', 'fn', () async {
        reportDiagnostic(a, 'adapter_failed', 'lambda');
      });
      expect(gotA, isEmpty);
      expect(gotB, hasLength(1));
    });

    test('the trace owner wins even when it has no onDiagnostic hook',
        () async {
      final silent = XRayTracer(
        serviceName: 'silent',
        sender: InMemorySender(),
        sampling: FixedRateSampler(1.0),
      );
      final send = brokenSendPinnedToA();
      expect(await silent.trace('op', () => send('req')), 'ok:req');
      expect(gotA, isEmpty);
    });

    test('a timer scheduled inside B\'s trace reports to B after it ends',
        () async {
      final fired = Completer<void>();
      await b.trace('op', () async {
        Timer(Duration.zero, () {
          reportDiagnostic(a, 'adapter_failed', 'late');
          fired.complete();
        });
      });
      expect(gotB, isEmpty);
      await fired.future;
      expect(gotA, isEmpty);
      expect(gotB.single.message, 'late');
    });
  });
}
