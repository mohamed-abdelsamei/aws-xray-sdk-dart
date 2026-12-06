import 'dart:async';
import 'dart:convert';

import 'package:aws_xray_sdk/aws_xray_sdk.dart';
// ignore: implementation_imports
import 'package:aws_xray_sdk/src/context/trace_scope.dart';
import 'package:test/test.dart';

void main() {
  late InMemorySender sender;
  late List<XRayDiagnostic> got;
  late XRayTracer tracer;

  setUp(() {
    sender = InMemorySender();
    got = [];
    tracer = XRayTracer(
      serviceName: 'svc',
      sender: sender,
      sampling: FixedRateSampler(1.0),
      onDiagnostic: got.add,
    );
  });

  List<XRayDiagnostic> lateWrites() =>
      got.where((d) => d.code == 'late_write').toList();

  String sentJson() => jsonEncode(sender.segments.single.toJson());

  group('late writes', () {
    test('an un-awaited capture finishing after the trace closed reports once',
        () async {
      final release = Completer<void>();
      late Future<void> pending;
      await tracer.trace('root', () async {
        pending = tracer.captureAsync('straggler', (_) => release.future);
      });
      final before = sentJson();
      expect(lateWrites(), isEmpty);

      release.complete();
      await pending;

      expect(lateWrites(), hasLength(1));
      expect(lateWrites().single.message, contains('straggler'));
      expect(sentJson(), before);
      expect(sender.segments, hasLength(1));
    });

    test('a span used after its capture returned reports once per scope',
        () async {
      late TraceContext leaked;
      late TraceContext other;
      await tracer.trace('root', () async {
        await tracer.captureAsync('kept', (span) async => leaked = span);
        await tracer.captureAsync('other', (span) async => other = span);
      });
      final before = sentJson();

      leaked.annotate('k', 'v');
      leaked.addMetadata('m', 1);
      leaked.setError(StateError('e'));
      leaked.setFault(StateError('f'));
      expect(lateWrites(), hasLength(1));
      expect(lateWrites().single.message, contains('kept'));

      other.annotate('k', 'v');
      expect(lateWrites(), hasLength(2));
      expect(lateWrites().last.message, contains('other'));
      expect(sentJson(), before);
    });

    test('a span used after its capture returned, inside a live trace',
        () async {
      late TraceContext leaked;
      await tracer.trace('root', () async {
        await tracer.captureAsync('done', (span) async => leaked = span);
        leaked.annotate('late', true);
      });
      expect(lateWrites(), hasLength(1));
      final subs = sender.segments.single.toJson()['subsegments'] as List;
      expect((subs.single as Map).containsKey('annotations'), isFalse);
    });

    test('tracer writes from a finalized trace zone report once per scope',
        () async {
      final release = Completer<void>();
      late Future<void> job;
      late Subsegment open;
      await tracer.trace('root', () async {
        open = tracer.beginSubsegment('manual');
        tracer.endSubsegment(open); // closed normally, before finalization
        job = () async {
          await release.future;
          tracer.annotate('a', 1);
          tracer.addMetadata('m', 1);
          tracer.recordSegmentHttp(const HttpData());
          tracer.endSubsegment(tracer.beginSubsegment('after'));
        }();
      });
      final before = sentJson();

      release.complete();
      await job;

      expect(lateWrites(), hasLength(1));
      expect(lateWrites().single.message, contains('root'));
      expect(sentJson(), before);
    });

    test('closing an unregistered subsegment after finalization reports',
        () async {
      final release = Completer<void>();
      late Future<void> job;
      await tracer.trace('root', () async {
        job = release.future.then(
            (_) => tracer.endSubsegment(Subsegment.begin(name: 'external')));
      });
      final before = sentJson();
      release.complete();
      await job;
      expect(lateWrites(), hasLength(1));
      expect(lateWrites().single.message, contains('external'));
      expect(sentJson(), before);
    });

    test('a subsegment begun and ended after finalization reports once',
        () async {
      final release = Completer<void>();
      late Future<void> job;
      await tracer.trace('root', () async {
        job = release.future
            .then((_) => tracer.endSubsegment(tracer.beginSubsegment('after')));
      });
      final before = sentJson();
      release.complete();
      await job;
      expect(lateWrites(), hasLength(1));
      expect(
        lateWrites().single.message,
        startsWith("X-Ray dropped child subsegment 'after' on 'root': "
            'written after the entity was serialized;'),
      );
      expect(sentJson(), before);
    });

    test('the message names the dropped write and the entity', () async {
      late TraceContext leaked;
      await tracer.trace('root', () async {
        await tracer.captureAsync('x', (span) async => leaked = span);
      });
      leaked.annotate('k', 'v');
      expect(
        lateWrites().single.message,
        startsWith("X-Ray dropped annotation 'k' on 'x': "
            'written after the entity was serialized;'),
      );
    });

    test('a leaked span reports to the owner of its trace, not the caller',
        () async {
      final gotA = <XRayDiagnostic>[];
      final gotC = <XRayDiagnostic>[];
      final a = XRayTracer(
        serviceName: 'a',
        sender: InMemorySender(),
        sampling: FixedRateSampler(1.0),
        onDiagnostic: gotA.add,
      );
      final c = XRayTracer(
        serviceName: 'c',
        sender: InMemorySender(),
        sampling: FixedRateSampler(1.0),
        onDiagnostic: gotC.add,
      );
      late TraceContext leaked;
      // Tracer A opens the capture, but the trace belongs to `tracer`.
      await tracer.trace('owner', () async {
        await a.captureAsync('leaky', (span) async => leaked = span);
      });
      // The late write happens inside a later trace owned by C.
      await c.trace('later', () async => leaked.annotate('k', 'v'));

      expect(lateWrites(), hasLength(1));
      expect(lateWrites().single.message, contains('leaky'));
      expect(gotA, isEmpty);
      expect(gotC, isEmpty);
    });

    test('a swept span closed late stays silent', () async {
      final release = Completer<void>();
      late Future<void> job;
      await tracer.trace('root', () async {
        final sub = tracer.beginSubsegment('undrained');
        job = release.future.then((_) => tracer.endSubsegment(sub));
      });
      final before = sentJson();
      expect(before, contains('"incomplete":true'));

      release.complete();
      await job;
      expect(got, isEmpty);
      expect(sentJson(), before);
    });

    test('a well-behaved trace reports nothing', () async {
      await tracer.trace('root', () async {
        tracer.annotate('a', 1);
        await tracer.captureAsync('child', (span) async {
          span.annotate('b', 2);
          tracer.endSubsegment(tracer.beginSubsegment('leaf'));
        });
      });
      expect(got, isEmpty);
    });

    test('late writes on the lambda path report to the owner', () async {
      final release = Completer<void>();
      late Future<void> job;
      await tracer.runLambda(
        TraceId.generate(),
        '0123456789abcdef',
        'handler',
        () async {
          job = release.future.then((_) => tracer.annotate('a', 1));
        },
      );
      final packets = List.of(sender.packets);
      release.complete();
      await job;
      expect(lateWrites(), hasLength(1));
      expect(sender.packets, packets);
    });

    test('late writes on an unsampled lambda trace are reported', () async {
      final release = Completer<void>();
      late Future<void> job;
      await tracer.runLambda(
        TraceId.generate(),
        '0123456789abcdef',
        'handler',
        () async {
          job = release.future.then((_) => tracer.annotate('a', 1));
        },
        sampled: false,
      );
      release.complete();
      await job;
      expect(lateWrites(), hasLength(1));
      expect(sender.packets, isEmpty);
    });

    test('a late write never throws without a hook', () async {
      final quiet = XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
      );
      late TraceContext leaked;
      await quiet.trace('root', () async {
        await quiet.captureAsync('c', (span) async => leaked = span);
      });
      expect(() => leaked.annotate('k', 'v'), returnsNormally);
    });
  });

  group('TraceScope', () {
    test('serializing the same scope twice is caught', () {
      final root = TraceScope.root(
        id: '0123456789abcdef',
        name: 'r',
        namespace: 'local',
        startTime: 1,
      );
      root.toSubsegment();
      expect(root.toSubsegment, throwsA(isA<AssertionError>()));
    });
  });
}
