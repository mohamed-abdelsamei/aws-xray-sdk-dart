import 'package:aws_xray_sdk/aws_xray_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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

const _root = '1-5759e988-bd862e3fe1be46a994272793';
const _parent = '53995c3f42cd8ad8';

String _header(String? sampledField) => [
      'Root=$_root',
      'Parent=$_parent',
      if (sampledField != null) sampledField,
    ].join(';');

/// Runs [body] via [XRayTracer.trace] or [XRay.trace] and returns the
/// outbound `X-Amzn-Trace-Id` an [XRayBaseClient] call inside it carried.
Future<String?> _traceWithOutbound(
  Future<void> Function(Future<void> Function() body) runner,
  XRayTracer? pinned,
) async {
  String? outbound;
  final inner = MockClient((req) async {
    outbound = req.headers['X-Amzn-Trace-Id'];
    return http.Response('ok', 200);
  });
  final client = XRayBaseClient(inner, pinned);
  await runner(() async {
    await client.get(Uri.parse('https://example.com/'));
  });
  return outbound;
}

void main() {
  tearDown(XRay.reset);

  group('trace() honors the upstream Sampled flag', () {
    test('Sampled=1 is emitted without calling a rejecting sampler', () async {
      final sender = InMemorySender();
      final sampler = _CountingSampler(false);
      final tracer =
          XRayTracer(serviceName: 'svc', sender: sender, sampling: sampler);

      final outbound = await _traceWithOutbound(
        (body) => tracer.trace('op', body, traceHeader: _header('Sampled=1')),
        tracer,
      );

      expect(sender.segments, hasLength(1));
      expect(sender.segments.single.traceId.toString(), _root);
      expect(sender.segments.single.parentId, _parent);
      expect(sampler.calls, 0);
      expect(outbound, contains('Sampled=1'));
    });

    test('Sampled=0 is dropped without calling an accepting sampler', () async {
      final sender = InMemorySender();
      final sampler = _CountingSampler(true);
      var drops = 0;
      final tracer = XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: sampler,
        onSampledDrop: (_) => drops++,
      );

      final outbound = await _traceWithOutbound(
        (body) => tracer.trace('op', body, traceHeader: _header('Sampled=0')),
        tracer,
      );

      expect(sender.segments, isEmpty);
      expect(drops, 1);
      expect(sampler.calls, 0);
      expect(outbound, contains('Sampled=0'));
    });

    final undecided = <String, String?>{
      'Sampled=?': _header('Sampled=?'),
      'no Sampled field': _header(null),
      'Sampled=x': _header('Sampled=x'),
      'no header': null,
    };
    for (final MapEntry(key: label, value: header) in undecided.entries) {
      for (final decision in [true, false]) {
        test('$label: the sampler decides once (returns $decision)', () async {
          final sender = InMemorySender();
          final sampler = _CountingSampler(decision);
          final tracer =
              XRayTracer(serviceName: 'svc', sender: sender, sampling: sampler);

          final outbound = await _traceWithOutbound(
            (body) => tracer.trace('op', body, traceHeader: header),
            tracer,
          );

          expect(sampler.calls, 1);
          expect(sender.segments, hasLength(decision ? 1 : 0));
          expect(outbound, contains('Sampled=${decision ? 1 : 0}'));
        });
      }
    }

    test('a malformed Root starts a fresh trace but keeps Sampled=1', () async {
      final sender = InMemorySender();
      final sampler = _CountingSampler(false);
      final tracer =
          XRayTracer(serviceName: 'svc', sender: sender, sampling: sampler);

      await tracer.trace('op', () async {},
          traceHeader: 'Root=not-a-trace-id;Parent=$_parent;Sampled=1');

      expect(sampler.calls, 0);
      expect(sender.segments, hasLength(1));
      final segment = sender.segments.single;
      expect(segment.traceId.toString(), isNot(contains('not-a-trace-id')));
      expect(segment.parentId, isNull);
    });
  });

  group('trustUpstreamSampling: false', () {
    test('defaults to true on the public constructor', () {
      expect(
          XRayTracer(serviceName: 'svc', sender: NoopSender())
              .trustUpstreamSampling,
          isTrue);
    });

    test('trace() ignores Sampled=1 but keeps Root and Parent linkage',
        () async {
      final sender = InMemorySender();
      final sampler = _CountingSampler(false);
      var dropped = <Segment>[];
      final tracer = XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: sampler,
        trustUpstreamSampling: false,
        onSampledDrop: (s) => dropped = [...dropped, s],
      );

      await tracer.trace('op', () async {}, traceHeader: _header('Sampled=1'));

      expect(sender.segments, isEmpty);
      expect(sampler.calls, 1);
      expect(dropped, hasLength(1));
      expect(dropped.single.traceId.toString(), _root);
      expect(dropped.single.parentId, _parent);
    });

    test('XRay.configure passes the opt-out to the tracer it builds', () async {
      final tracer = XRay.configure(
        serviceName: 'svc',
        sampling: _CountingSampler(false),
        trustUpstreamSampling: false,
        fromEnv: false,
        patchDartIoHttp: false,
      );
      expect(tracer.trustUpstreamSampling, isFalse);

      final outbound = await _traceWithOutbound(
        (body) => XRay.trace('op', body, traceHeader: _header('Sampled=1')),
        null,
      );
      expect(outbound, contains('Sampled=0'));
    });

    test('XRay.configure leaves a supplied tracer\'s setting alone', () async {
      final sender = InMemorySender();
      final sampler = _CountingSampler(false);
      final supplied =
          XRayTracer(serviceName: 'svc', sender: sender, sampling: sampler);

      final installed = XRay.configure(
        tracer: supplied,
        trustUpstreamSampling: false,
        patchDartIoHttp: false,
      );
      expect(installed.trustUpstreamSampling, isTrue);

      await XRay.trace('op', () async {}, traceHeader: _header('Sampled=1'));
      expect(sender.segments, hasLength(1));
      expect(sampler.calls, 0);
    });
  });

  group('the unconfigured no-op tracer', () {
    test('does not adopt Sampled=1 and emits nothing', () async {
      expect(XRay.isConfigured, isFalse);
      expect(XRay.tracer.trustUpstreamSampling, isFalse);

      final outbound = await _traceWithOutbound(
        (body) => XRay.trace('op', body, traceHeader: _header('Sampled=1')),
        null,
      );
      expect(outbound, contains('Sampled=0'));
    });
  });

  group('run(sampled:)', () {
    test('an explicit decision skips the sampler', () async {
      final sender = InMemorySender();
      final sampler = _CountingSampler(false);
      final tracer =
          XRayTracer(serviceName: 'svc', sender: sender, sampling: sampler);

      await tracer.run(tracer.beginSegment(), () async {}, sampled: true);

      expect(sender.segments, hasLength(1));
      expect(sampler.calls, 0);
    });

    test('null or omitted consults the sampler once', () async {
      final sender = InMemorySender();
      final sampler = _CountingSampler(true);
      final tracer =
          XRayTracer(serviceName: 'svc', sender: sender, sampling: sampler);

      await tracer.run(tracer.beginSegment(), () async {});
      expect(sampler.calls, 1);
      await tracer.run(tracer.beginSegment(), () async {}, sampled: null);
      expect(sampler.calls, 2);
      expect(sender.segments, hasLength(2));
    });
  });
}
