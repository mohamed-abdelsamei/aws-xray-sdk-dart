import 'dart:io';

import '../models/http_data.dart';
import '../models/segment.dart';
import '../models/trace_id.dart';
import '../models/trace_header.dart';
import '../tracer.dart';

/// Extracts X-Ray trace context from an incoming HTTP request's
/// `X-Amzn-Trace-Id` header and runs [handler] inside [XRayTracer.run].
///
/// If the header carries a `Parent=` (segment ID from the upstream service),
/// it is set on the segment so the X-Ray service map correctly links this
/// service as a downstream node.
///
/// The request method and path are forwarded into the sampling decision (so
/// path/method-based rules can match), and the request (method, url) and
/// response (status, content length) are recorded on the segment's `http`
/// block for the service map.
///
/// The header's `Sampled=1` / `Sampled=0` decision is honored as-is (even when
/// `Root=` is invalid and a fresh trace starts) unless [tracer] was built with
/// `trustUpstreamSampling: false`; for `Sampled=?`, a missing or unrecognised
/// flag, or no header, the tracer's sampling strategy decides. Public-facing
/// services (behind an internet-facing ALB, or an API Gateway REST API with
/// tracing disabled) should opt out so clients cannot force tracing.
///
/// The decision actually used is echoed on the response's `x-amzn-trace-id`
/// header as `Sampled=0|1`, which answers a caller's `Sampled=?`. The header
/// is set before [handler] runs, so it is present even when the handler
/// closes the response itself. A handler that sets its own `x-amzn-trace-id`
/// response header replaces it.
///
/// Usage with `dart:io` [HttpServer]:
/// ```dart
/// server.listen((request) async {
///   await handleTraced(request, tracer, () => handleRequest(request));
/// });
/// ```
Future<T> handleTraced<T>(
  HttpRequest request,
  XRayTracer tracer,
  Future<T> Function() handler, {
  String? serviceName,
}) async {
  final upstreamHeader = request.headers.value('x-amzn-trace-id') ?? '';
  final upstreamTraceId = TraceId.tryParse(upstreamHeader);
  final upstreamSampled = tracer.trustUpstreamSampling
      ? TraceId.parseSampled(upstreamHeader)
      : null;

  final segment = Segment.begin(
    name: serviceName ?? tracer.serviceName,
    traceId: upstreamTraceId ?? TraceId.generate(),
    parentId: validParentId(upstreamHeader),
  );

  final method = request.method;
  final urlPath = request.uri.path.isEmpty ? '/' : request.uri.path;

  return tracer.run(
    segment,
    () async {
      final response = request.response;
      // Echo the decision before the handler runs: a normal handler closes
      // the response, after which headers are immutable. Read isSampled
      // inside the zone so it reflects the real decision (off-zone the getter
      // fails open to `true`). A set that throws (e.g. a response already
      // committed by the caller) is swallowed.
      try {
        response.headers.set(
          'x-amzn-trace-id',
          buildTraceHeader(
            traceId: segment.traceId.toString(),
            segmentId: segment.id,
            sampled: tracer.isSampled,
          ),
        );
      } catch (_) {}
      var threw = true;
      try {
        final result = await handler();
        threw = false;
        return result;
      } finally {
        // Record the request and response on the segment so this node appears
        // in the X-Ray service map with method/url/status. `traced: true`
        // marks that the trace header was forwarded downstream.
        //
        // When the handler threw before assigning a status, `statusCode` is
        // still dart:io's default 200 — recording that would mislabel a
        // faulted request as a success, so the status is omitted and the
        // fault recorded by run() stands alone.
        //
        // `contentLength` is whatever the handler set on the response (−1 /
        // absent when unset); it is the declared length, not bytes written.
        tracer.recordSegmentHttp(HttpData(
          request: HttpRequestData(
            method: method,
            // requestedUri reconstructs the full URL (scheme://host/path) —
            // the X-Ray schema's http.request.url field expects a full URL,
            // and request.uri is only the path + query.
            url: request.requestedUri.toString(),
            traced: true,
          ),
          response: threw
              ? null
              : HttpResponseData(
                  status: response.statusCode,
                  contentLength: response.contentLength >= 0
                      ? response.contentLength
                      : null,
                ),
        ));
      }
    },
    httpMethod: method,
    urlPath: urlPath,
    sampled: upstreamSampled,
  );
}
