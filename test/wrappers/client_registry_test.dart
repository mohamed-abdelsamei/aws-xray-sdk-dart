import 'package:aws_xray_sdk/aws_xray_sdk.dart';
// ignore: implementation_imports
import 'package:aws_xray_sdk/src/wrappers/client_registry.dart';
import 'package:test/test.dart';

// A minimal stub client type for registry tests.
class _StubClient {
  const _StubClient(this.id);
  final String id;
}

// Minimal no-op adapters for test registrations.
SmithyRequestAdapter<Object> _noopRequestAdapter(Object req) => (
      operationName: 'Test',
      method: 'POST',
      url: 'https://example.com',
      body: const {},
      withTraceHeader: (r, h) => r,
    );

SmithyResponseAdapter<Object> _noopResponseAdapter(Object res) => (
      statusCode: 200,
      contentLength: null,
      requestId: null,
      region: null,
      errorCode: null,
    );

// A stub client that carries its send function, so a rebuild can wrap it.
class _SendClient {
  const _SendClient(this.send);
  final Future<Object> Function(Object) send;
}

void _registerSendClient(String operationName) =>
    XRay.registerClient<_SendClient>(
      requestAdapter: (req) => (
        operationName: operationName,
        method: 'POST',
        url: 'https://example.com',
        body: const {},
        withTraceHeader: (r, h) => r,
      ),
      responseAdapter: _noopResponseAdapter,
      rebuild: (client, wrapSend) => _SendClient(wrapSend(client.send)),
    );

void main() {
  group('ClientRegistry', () {
    tearDown(() {
      // Clean up registrations added during tests.
      clientRegistry.remove(_StubClient);
      clientRegistry.remove(_SendClient);
    });

    test('the last registration wins; already-wrapped clients keep theirs',
        () async {
      final sender = InMemorySender();
      final tracer = XRayTracer(
        serviceName: 'svc',
        sender: sender,
        sampling: FixedRateSampler(1.0),
      );
      final raw = _SendClient((req) async => req);

      _registerSendClient('Old');
      final before = XRay.fromClient(raw, tracer: tracer);
      _registerSendClient('New');
      final after = XRay.fromClient(raw, tracer: tracer);

      await tracer.trace('op', () async {
        await before.send('a');
        await after.send('b');
      });

      final names =
          sender.segments.single.subsegments.map((s) => s.name).toList();
      expect(names, ['Old', 'New']);
    });

    test('registerClient stores a descriptor for the type', () {
      XRay.registerClient<_StubClient>(
        namespace: 'AWS::Stub',
        requestAdapter: _noopRequestAdapter,
        responseAdapter: _noopResponseAdapter,
        rebuild: (original, _) => original,
      );

      final desc = descriptorFor<_StubClient>();
      expect(desc, isNotNull);
      expect(desc!.namespace, 'aws');
    });

    test('descriptorFor returns null for unregistered type', () {
      expect(descriptorFor<_StubClient>(), isNull);
    });

    test('fromClient throws StateError for unregistered type', () {
      final tracer = XRayTracer(
        serviceName: 'svc',
        sender: NoopSender(),
        sampling: FixedRateSampler(1.0),
      );
      expect(
        () => XRay.fromClient(const _StubClient('y'), tracer: tracer),
        throwsA(isA<StateError>()),
      );
    });

    test('fromClient calls rebuild and returns new client', () {
      _StubClient? rebuildReceived;
      XRay.registerClient<_StubClient>(
        namespace: 'AWS::Stub',
        requestAdapter: _noopRequestAdapter,
        responseAdapter: _noopResponseAdapter,
        rebuild: (original, wrapSend) {
          rebuildReceived = original;
          return _StubClient('wrapped-${original.id}');
        },
      );

      final tracer = XRayTracer(
        serviceName: 'svc',
        sender: NoopSender(),
        sampling: FixedRateSampler(1.0),
      );
      final original = const _StubClient('original');
      final wrapped = XRay.fromClient(original, tracer: tracer);

      expect(rebuildReceived?.id, 'original');
      expect(wrapped.id, 'wrapped-original');
    });

    test('registering the same type twice overwrites the descriptor', () {
      XRay.registerClient<_StubClient>(
        namespace: 'AWS::First',
        requestAdapter: _noopRequestAdapter,
        responseAdapter: _noopResponseAdapter,
        rebuild: (o, _) => o,
      );
      XRay.registerClient<_StubClient>(
        namespace: 'AWS::Second',
        requestAdapter: _noopRequestAdapter,
        responseAdapter: _noopResponseAdapter,
        rebuild: (o, _) => o,
      );

      final desc = descriptorFor<_StubClient>();
      expect(desc!.namespace, 'aws');
    });

    test('custom non-AWS namespace normalizes to remote', () {
      XRay.registerClient<_StubClient>(
        namespace: 'custom',
        requestAdapter: _noopRequestAdapter,
        responseAdapter: _noopResponseAdapter,
        rebuild: (o, _) => o,
      );

      final desc = descriptorFor<_StubClient>();
      expect(desc!.namespace, 'remote');
    });
  });
}
