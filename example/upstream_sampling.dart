// Example: continuing a trace and honoring the caller's sampling decision.
//
// An incoming X-Amzn-Trace-Id header carries the caller's decision:
//   Sampled=1 / Sampled=0  — used as-is; the local sampler is not consulted.
//   Sampled=? / no flag    — the local sampler decides.
// That keeps one decision for the whole distributed trace, so a sampled
// upstream request is not dropped (or an unsampled one resurrected) halfway.
//
// Public-facing services that receive headers from untrusted clients (for
// example behind an internet-facing ALB) should opt out with
// `trustUpstreamSampling: false`: Root=/Parent= linkage is still applied, but
// the local sampler decides, so a client cannot force every request traced.
//
// Runs with no daemon: InMemorySender records what would have been sent.

import 'package:aws_xray_sdk/aws_xray_sdk.dart';

const _root =
    'Root=1-5759e988-bd862e3fe1be46a994272793;Parent=53995c3f42cd8ad8';

void main() async {
  print('=== Upstream sampling ===\n');

  // A local sampler that never samples, so any emitted segment below was
  // sampled because of the upstream header, not by chance.
  final sender = InMemorySender();
  final tracer = XRayTracer(
    serviceName: 'orders',
    sender: sender,
    sampling: FixedRateSampler(0.0),
  );

  print('1. Default tracer (trusts upstream Sampled=):');
  for (final flag in ['Sampled=1', 'Sampled=0', 'Sampled=?']) {
    await _handle(tracer, sender, '$_root;$flag');
  }

  // Same sampler, but the incoming flag is ignored. Linkage is kept.
  final edgeSender = InMemorySender();
  final edgeTracer = XRayTracer(
    serviceName: 'public-api',
    sender: edgeSender,
    sampling: FixedRateSampler(0.0),
    trustUpstreamSampling: false,
  );

  print('\n2. Edge tracer (trustUpstreamSampling: false):');
  await _handle(edgeTracer, edgeSender, '$_root;Sampled=1');

  // Per-call override: run(sampled:) applies a decision you already have,
  // whatever the tracer's trust setting.
  print('\n3. Explicit run(sampled: true) on the edge tracer:');
  edgeSender.clear();
  await edgeTracer.run(
    Segment.begin(name: 'internal-job', traceId: TraceId.generate()),
    () async => print('  sampled=${edgeTracer.isSampled}'),
    sampled: true,
  );
  print('  emitted=${edgeSender.segments.length}');
}

Future<void> _handle(
    XRayTracer tracer, InMemorySender sender, String header) async {
  sender.clear();
  await tracer.trace('handle-request', traceHeader: header, () async {
    // isSampled is the decision outbound calls will advertise downstream.
    // To answer a caller's Sampled=? yourself, build the response header
    // from it (handleTraced does this for you).
    print('  ${header.split(';').last.padRight(10)} '
        'sampled=${tracer.isSampled}');
  });
  final emitted = sender.segments;
  final linked = emitted.isNotEmpty
      ? ' trace=${emitted.single.traceId} parent=${emitted.single.parentId}'
      : '';
  print('             emitted=${emitted.length}$linked');
}
