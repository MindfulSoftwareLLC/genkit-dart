// Copyright 2025 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'dart:async';
import 'dart:convert';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';

// `OTel.tracerProvider().getTracer(...)` returns a late-binding proxy,
// so this module-load capture stays correct after the host application
// later calls `OTel.initialize`. Pre-init the proxy resolves to a noop
// tracer; post-init it resolves to the real SDK-backed tracer. See
// `lib/src/trace/late_binding_tracer.dart` in dartastic_opentelemetry
// for the design rationale.
final _tracer = OTel.tracerProvider().getTracer('genkit-dart');

typedef TelemetryContext = ({
  Map<String, String> attributes,
  String traceId,
  String spanId,
});

Future<Output> runInNewSpan<Input, Output>(
  String name,
  Future<Output> Function(TelemetryContext) fn, {
  String? actionType,
  Input? input,
  Map<String, String>? attributes,
}) async {
  // Genkit propagates its own active context via a Zone value rather
  // than relying on the OTel SDK's Zone-based mechanism — preserved
  // from the original Workiva-based implementation so existing Genkit
  // callers that thread context through this key continue to work.
  final parentContext = Zone.current[#api.context] as Context?;

  final attrMap = <String, Object>{
    'genkit:name': name,
    if (actionType != null) 'genkit:type': actionType,
    // tmp hack — flows additionally tag themselves with the flow name
    // under a metadata key that downstream tooling expects.
    if (actionType == 'flow') 'genkit:metadata:flow:name': name,
  };
  if (input != null) {
    try {
      attrMap['genkit:input'] = jsonEncode(input);
    } catch (e) {
      attrMap['genkit:input'] = 'Unable to encode input: $e';
    }
  }
  attributes?.forEach((key, value) => attrMap[key] = value);
  final spanAttributes = OTel.attributesFromMap(attrMap);

  final span = parentContext == null
      ? _tracer.startSpan(name, attributes: spanAttributes)
      : _tracer.startSpan(
          name,
          context: parentContext,
          attributes: spanAttributes,
        );
  return runZoned(
    () async {
      try {
        final telemetryContext = (
          attributes: <String, String>{},
          traceId: span.spanContext.traceId.toString(),
          spanId: span.spanContext.spanId.toString(),
        );
        final output = await fn(telemetryContext);
        telemetryContext.attributes.forEach((key, value) {
          span.setStringAttribute<String>(key, value);
        });
        try {
          span.setStringAttribute<String>('genkit:output', jsonEncode(output));
        } catch (e) {
          // Ignore json encoding errors for output
          span.setStringAttribute<String>(
            'genkit:output',
            'Unable to encode output: $e',
          );
        }
        return output;
      } catch (e, s) {
        span
          ..setStatus(SpanStatusCode.Error, e.toString())
          ..recordException(e, stackTrace: s);
        rethrow;
      } finally {
        span.end();
      }
    },
    zoneValues: {#api.context: Context.current.withSpan(span)},
  );
}
