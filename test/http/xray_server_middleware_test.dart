import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

class _RecordingSender extends Sender {
  final List<Map<String, Object?>> sent = [];

  @override
  Future<void> send(Segment segment) async {
    sent.add(jsonDecode(jsonEncode(segment.toJson())) as Map<String, Object?>);
  }

  @override
  Future<void> close() async {}

  Map<String, Object?> get last => sent.last;
}

void main() {
  group('handleTraced', () {
    late HttpServer server;
    late _RecordingSender sender;

    // Builds a tracer with the given sampling rate, serves one request through
    // handleTraced, and returns the response's x-amzn-trace-id header.
    Future<String?> serveAndCapture({
      required double rate,
      String? requestTraceHeader,
      Future<void> Function()? handler,
      String path = '/orders',
    }) async {
      sender = _RecordingSender();
      final tracer = XRayTracer(
        serviceName: 'edge-svc',
        sender: sender,
        sampling: FixedRateSampler(rate),
      );

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await handleTraced(req, tracer, () async {
          await handler?.call();
          req.response.statusCode = 200;
        });
        await req.response.close();
      });

      final client = HttpClient();
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:${server.port}$path'));
      if (requestTraceHeader != null) {
        req.headers.set('x-amzn-trace-id', requestTraceHeader);
      }
      final res = await req.close();
      final header = res.headers.value('x-amzn-trace-id');
      await res.drain<void>();
      client.close();
      return header;
    }

    tearDown(() async {
      await server.close(force: true);
    });

    test('response header carries Sampled=1 for a sampled trace', () async {
      final header = await serveAndCapture(rate: 1.0);
      expect(header, isNotNull);
      expect(header, contains('Sampled=1'));
    });

    test('response header carries Sampled=0 for an unsampled trace', () async {
      // Guards the bug where isSampled was read outside the run zone (fail-open
      // to true), always emitting Sampled=1 regardless of the real decision.
      final header = await serveAndCapture(rate: 0.0);
      expect(header, isNotNull);
      expect(header, contains('Sampled=0'));
    });

    test('continues the upstream trace id and parent', () async {
      final upstreamTrace = TraceId.generate();
      final upstream = 'Root=$upstreamTrace;Parent=1111aaaa2222bbbb;Sampled=1';

      await serveAndCapture(rate: 1.0, requestTraceHeader: upstream);

      final seg = sender.last;
      expect(seg['trace_id'], upstreamTrace.toString());
      expect(seg['parent_id'], '1111aaaa2222bbbb');
    });

    test('invalid Root drops Parent and starts a fresh trace', () async {
      await serveAndCapture(
        rate: 1.0,
        requestTraceHeader: 'Root=bad;Parent=53995c3f42cd8ad8',
      );

      final seg = sender.last;
      expect(seg['trace_id'], matches(r'^1-[0-9a-f]{8}-[0-9a-f]{24}$'));
      expect(seg.containsKey('parent_id'), isFalse);
    });

    test('malformed Parent is omitted under a valid Root', () async {
      final upstreamTrace = TraceId.generate();
      await serveAndCapture(
        rate: 1.0,
        requestTraceHeader: 'Root=$upstreamTrace;Parent=xyz;Sampled=1',
      );

      final seg = sender.last;
      expect(seg['trace_id'], upstreamTrace.toString());
      expect(seg.containsKey('parent_id'), isFalse);
    });

    test('non-hex Root does not throw AssertionError', () async {
      // The response trace header is built with asserts on; a non-hex Root
      // that slipped through tryParse used to fail here.
      final header = await serveAndCapture(
        rate: 1.0,
        requestTraceHeader:
            'Root=1-zzzzzzzz-bd862e3fe1be46a994272793;Parent=zzzzzzzzzzzzzzzz',
      );

      expect(header, isNotNull);
      expect(header, isNot(contains('zzzzzzzz')));
      expect(sender.last.containsKey('parent_id'), isFalse);
    });

    test('response header reuses the same root trace id', () async {
      final upstreamTrace = TraceId.generate();
      final header = await serveAndCapture(
        rate: 1.0,
        requestTraceHeader: 'Root=$upstreamTrace;Sampled=1',
      );
      expect(header, contains('Root=$upstreamTrace'));
    });

    test('recorded url has no query string', () async {
      await serveAndCapture(
        rate: 1.0,
        path: '/orders?X-Amz-Signature=abc',
      );

      final http = sender.last['http'] as Map<String, Object?>;
      final request = http['request'] as Map<String, Object?>;
      expect(request['url'], 'http://127.0.0.1:${server.port}/orders');
    });

    test('records request and response http data on the segment', () async {
      await serveAndCapture(rate: 1.0);

      final http = sender.last['http'] as Map<String, Object?>;
      final request = http['request'] as Map<String, Object?>;
      final response = http['response'] as Map<String, Object?>;

      expect(request['method'], 'GET');
      expect(request['url'], contains('/orders'));
      expect(request['traced'], true);
      expect(response['status'], 200);
    });

    test('a thrown handler records a fault and omits the response status',
        () async {
      // statusCode defaults to 200 in dart:io; recording it for a handler that
      // threw before setting one would mislabel a faulted request as a 200
      // success. The status must be omitted, leaving run()'s fault to stand.
      sender = _RecordingSender();
      final tracer = XRayTracer(
        serviceName: 'edge-svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
      );
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        try {
          await handleTraced(req, tracer, () async {
            throw StateError('boom');
          });
        } catch (_) {
          req.response.statusCode = 500;
        }
        await req.response.close();
      });

      final client = HttpClient();
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:${server.port}/orders'));
      final res = await req.close();
      await res.drain<void>();
      client.close();

      final seg = sender.last;
      expect(seg['fault'], true);
      final http = seg['http'] as Map<String, Object?>;
      expect(http['request'], isNotNull);
      expect(http.containsKey('response'), isFalse,
          reason: 'status must be omitted when the handler threw');
    });

    test('runs the handler inside an active trace zone', () async {
      Segment? captured;
      final upstreamTrace = TraceId.generate();
      // The handler reads the active segment via a fresh tracer call; assert it
      // is the continued trace, proving the handler ran inside run().
      sender = _RecordingSender();
      final tracer = XRayTracer(
        serviceName: 'edge-svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
      );
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await handleTraced(req, tracer, () async {
          captured = tracer.currentSegment;
          req.response.statusCode = 200;
        });
        await req.response.close();
      });

      final client = HttpClient();
      final r =
          await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/x'))
            ..headers.set('x-amzn-trace-id', 'Root=$upstreamTrace;Sampled=1');
      final res = await r.close();
      await res.drain<void>();
      client.close();

      expect(captured, isNotNull);
      expect(captured!.traceId.toString(), upstreamTrace.toString());
    });
  });

  group('handleTraced response status flags', () {
    late HttpServer server;
    late InMemorySender sender;

    tearDown(() async {
      await server.close(force: true);
    });

    // Serves one request whose handler runs [handler], and returns the
    // segment the tracer sent for it.
    Future<Segment> serve(Future<void> Function(HttpResponse) handler) async {
      sender = InMemorySender();
      final tracer = XRayTracer(
        serviceName: 'edge-svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
      );
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        try {
          await handleTraced(req, tracer, () => handler(req.response));
        } catch (_) {
          req.response.statusCode = 500;
        }
        await req.response.close();
      });

      final client = HttpClient();
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:${server.port}/orders'));
      final res = await req.close();
      await res.drain<void>();
      client.close();
      return sender.segments.single;
    }

    Future<Segment> serveStatus(int status) =>
        serve((response) async => response.statusCode = status);

    test('200 sets no flags', () async {
      final seg = await serveStatus(200);
      expect(seg.http?.response?.status, 200);
      expect((seg.error, seg.throttle, seg.fault), (false, false, false));
    });

    test('404 sets error only', () async {
      final seg = await serveStatus(404);
      expect((seg.error, seg.throttle, seg.fault), (true, false, false));
    });

    test('429 sets throttle and error', () async {
      final seg = await serveStatus(429);
      expect((seg.error, seg.throttle, seg.fault), (true, true, false));
    });

    test('500 sets fault only', () async {
      final seg = await serveStatus(500);
      expect((seg.error, seg.throttle, seg.fault), (false, false, true));
    });

    test('a throwing handler records a fault with its cause and no status',
        () async {
      final seg = await serve((_) async => throw StateError('boom'));
      expect(seg.http?.response, isNull);
      expect((seg.error, seg.throttle, seg.fault), (false, false, true));
      expect(seg.cause?.exceptions.single.message, contains('boom'));
    });
  });

  group('handleTraced upstream sampling', () {
    late HttpServer server;
    late InMemorySender sender;
    late _CountingSampler sampler;

    const root = '1-5759e988-bd862e3fe1be46a994272793';
    const parent = '53995c3f42cd8ad8';

    tearDown(() async {
      await server.close(force: true);
    });

    // Serves one request through handleTraced whose handler makes an
    // outbound traced call and then closes the response itself, as a normal
    // dart:io handler does. Returns the response trace header and the
    // outbound trace header; waits until handleTraced has finished.
    Future<({String? response, String? outbound})> serve({
      required bool decision,
      String? requestTraceHeader,
      bool trust = true,
      void Function(Segment)? onSampledDrop,
    }) async {
      sender = InMemorySender();
      sampler = _CountingSampler(decision);
      final tracer = XRayTracer(
        serviceName: 'edge-svc',
        sender: sender,
        sampling: sampler,
        trustUpstreamSampling: trust,
        onSampledDrop: onSampledDrop,
      );
      String? outbound;
      final downstream = XRayBaseClient(
        MockClient((req) async {
          outbound = req.headers['X-Amzn-Trace-Id'];
          return http.Response('ok', 200);
        }),
        tracer,
      );
      final done = Completer<void>();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await handleTraced(req, tracer, () async {
          await downstream.get(Uri.parse('https://example.com/'));
          req.response.statusCode = 200;
          await req.response.close();
        });
        done.complete();
      });

      final client = HttpClient();
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:${server.port}/orders'));
      if (requestTraceHeader != null) {
        req.headers.set('x-amzn-trace-id', requestTraceHeader);
      }
      final res = await req.close();
      final header = res.headers.value('x-amzn-trace-id');
      await res.drain<void>();
      client.close();
      await done.future;
      return (response: header, outbound: outbound);
    }

    test('Sampled=1 is honored without calling a rejecting sampler', () async {
      final r = await serve(
          decision: false,
          requestTraceHeader: 'Root=$root;Parent=$parent;Sampled=1');
      expect(sampler.calls, 0);
      expect(sender.segments, hasLength(1));
      expect(r.outbound, contains('Sampled=1'));
      expect(r.response, contains('Sampled=1'));
    });

    test('Sampled=0 is honored without calling an accepting sampler', () async {
      var drops = 0;
      final r = await serve(
        decision: true,
        requestTraceHeader: 'Root=$root;Parent=$parent;Sampled=0',
        onSampledDrop: (_) => drops++,
      );
      expect(sampler.calls, 0);
      expect(sender.segments, isEmpty);
      expect(drops, 1);
      expect(r.outbound, contains('Sampled=0'));
      expect(r.response, contains('Sampled=0'));
    });

    final undecided = <String, String?>{
      'Sampled=?': 'Root=$root;Parent=$parent;Sampled=?',
      'no Sampled field': 'Root=$root;Parent=$parent',
      'Sampled=x': 'Root=$root;Parent=$parent;Sampled=x',
      'no header': null,
    };
    for (final MapEntry(key: label, value: header) in undecided.entries) {
      for (final decision in [true, false]) {
        test(
            '$label: the sampler decides once and the response echoes it '
            '(returns $decision)', () async {
          final r = await serve(decision: decision, requestTraceHeader: header);
          final flag = 'Sampled=${decision ? 1 : 0}';
          expect(sampler.calls, 1);
          expect(sender.segments, hasLength(decision ? 1 : 0));
          expect(r.outbound, contains(flag));
          expect(r.response, contains(flag));
        });
      }
    }

    test('a malformed Root starts a fresh trace but keeps Sampled=1', () async {
      final r = await serve(
          decision: false,
          requestTraceHeader: 'Root=bad;Parent=$parent;Sampled=1');
      expect(sampler.calls, 0);
      expect(sender.segments, hasLength(1));
      expect(sender.segments.single.traceId.toString(), isNot(root));
      expect(r.response, contains('Sampled=1'));
    });

    test('trustUpstreamSampling: false ignores Sampled=1 and keeps linkage',
        () async {
      final dropped = <Segment>[];
      final r = await serve(
        decision: false,
        trust: false,
        requestTraceHeader: 'Root=$root;Parent=$parent;Sampled=1',
        onSampledDrop: dropped.add,
      );
      expect(sampler.calls, 1);
      expect(sender.segments, isEmpty);
      expect(dropped.single.traceId.toString(), root);
      expect(dropped.single.parentId, parent);
      expect(r.response, contains('Sampled=0'));
    });
  });
}
