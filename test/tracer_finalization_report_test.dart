import 'package:aws_xray_sdk/aws_xray_sdk.dart';
import 'package:aws_xray_sdk/src/tracer.dart'
    show runWithFinalizationFaultForTesting;
import 'package:test/test.dart';

/// A Sender whose send always throws, so `closeSegment` reports the failure.
class _ThrowingSender extends Sender {
  @override
  Future<void> send(Segment segment) async => throw StateError('send boom');

  @override
  Future<void> close() async {}
}

void main() {
  final fault = StateError('finalization boom');

  group('a finalization throw before the send', () {
    late InMemorySender sender;
    late List<(Segment, Object)> reports;

    XRayTracer tracer({double rate = 1.0}) => XRayTracer(
          serviceName: 'svc',
          sender: sender,
          sampling: FixedRateSampler(rate),
          onSendError: (s, e) => reports.add((s, e)),
        );

    setUp(() {
      sender = InMemorySender();
      reports = [];
    });

    test('sampled run: onSendError once with the segment, result unchanged',
        () async {
      final t = tracer();
      final segment = t.beginSegment();
      final result = await runWithFinalizationFaultForTesting(
        fault,
        () => t.run(segment, () async => 'ok'),
      );

      expect(result, 'ok');
      expect(reports, hasLength(1));
      expect(reports.single.$1.id, segment.id);
      expect(reports.single.$1.traceId, segment.traceId);
      expect(identical(reports.single.$2, fault), isTrue);
      expect(sender.segments, isEmpty);
    });

    test('sampled run: the original exception propagates unchanged', () async {
      final t = tracer();
      final original = const FormatException('real failure');
      Object? caught;
      try {
        await runWithFinalizationFaultForTesting(
          fault,
          () => t.run(t.beginSegment(), () async => throw original),
        );
      } catch (e) {
        caught = e;
      }

      expect(identical(caught, original), isTrue);
      expect(reports, hasLength(1));
    });

    test('sampled run via sampled: true also reports', () async {
      final t = tracer(rate: 0.0);
      await runWithFinalizationFaultForTesting(
        fault,
        () => t.run(t.beginSegment(), () async => 1, sampled: true),
      );
      expect(reports, hasLength(1));
    });

    test('unsampled run: onSendError does not fire', () async {
      final t = tracer(rate: 0.0);
      final result = await runWithFinalizationFaultForTesting(
        fault,
        () => t.run(t.beginSegment(), () async => 'ok'),
      );

      expect(result, 'ok');
      expect(reports, isEmpty);
    });

    test('unsampled runLambda: onSendError does not fire', () async {
      final t = tracer();
      await runWithFinalizationFaultForTesting(
        fault,
        () => t.runLambda(
            TraceId.generate(), 'abcdef1234567890', 'handler', () async => 'ok',
            sampled: false),
      );
      expect(reports, isEmpty);
    });

    test('sampled runLambda: onSendError once with the virtual segment',
        () async {
      final t = tracer();
      final result = await runWithFinalizationFaultForTesting(
        fault,
        () => t.runLambda(
            TraceId.generate(), 'abcdef1234567890', 'handler', () async => 42),
      );

      expect(result, 42);
      expect(reports, hasLength(1));
      expect(reports.single.$1.name, 'handler');
      expect(sender.packets, isEmpty);
    });

    test('a throwing onSendError never faults the app', () async {
      final t = XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
        onSendError: (_, __) => throw StateError('hook boom'),
      );
      final result = await runWithFinalizationFaultForTesting(
        fault,
        () => t.run(t.beginSegment(), () async => 'ok'),
      );
      expect(result, 'ok');
    });
  });

  group('no double report', () {
    test('a send failure reported by closeSegment fires onSendError once',
        () async {
      final reports = <Object>[];
      final t = XRayTracer(
        serviceName: 'svc',
        sender: _ThrowingSender(),
        sampling: FixedRateSampler(1.0),
        onSendError: (_, e) => reports.add(e),
      );
      final result = await t.run(t.beginSegment(), () async => 'ok');

      expect(result, 'ok');
      expect(reports, hasLength(1));
      expect(reports.single, isA<StateError>());
    });

    test('a runLambda encode failure fires onSendError once', () async {
      final sender = InMemorySender();
      final reports = <Object>[];
      final t = XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
        onSendError: (_, e) => reports.add(e),
      );
      final result = await t.runLambda(
        TraceId.generate(),
        'abcdef1234567890',
        'handler',
        () async {
          final cyclic = <String, Object>{};
          cyclic['self'] = cyclic;
          t.addMetadata('loop', cyclic); // unencodable
          return 'ok';
        },
      );

      expect(result, 'ok');
      expect(reports, hasLength(1));
      expect(sender.packets, isEmpty);
    });

    test('without a fault, a sampled run does not report', () async {
      final sender = InMemorySender();
      final reports = <Object>[];
      final t = XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
        onSendError: (_, e) => reports.add(e),
      );
      await t.run(t.beginSegment(), () async => 'ok');
      expect(reports, isEmpty);
      expect(sender.segments, hasLength(1));
    });
  });
}
