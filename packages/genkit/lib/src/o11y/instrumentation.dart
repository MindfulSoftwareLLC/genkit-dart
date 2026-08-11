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

/// The tracer, resolved per call rather than captured at module load.
///
/// Genkit is a library: it cannot require the host application to have
/// called `OTel.initialize` before any genkit code runs. The SDK's
/// `OTel.tracerProvider()` throws until that happens, so a module-load
/// capture cannot work — it would throw at import time in any host that
/// initializes later, or never.
///
/// So ask who is installed. The API lazily installs a no-op factory, and
/// `OTel.initialize` upgrades it to a real SDK factory; `isAPIFactory` is
/// how the SDK's own double-init guard tells them apart. When the SDK is
/// up, take the SDK's provider; when it is not, take the API's, which
/// no-ops rather than throwing. Both yield an [APITracer], because the
/// SDK's `Tracer implements APITracer`.
///
/// Resolving per call is also what makes a host that initializes AFTER
/// genkit loads work correctly: the next span picks up the real tracer.
APITracer get _tracer {
  final factory = OTelFactory.otelFactory;
  final sdkInitialized = factory != null && !factory.isAPIFactory;
  return sdkInitialized
      ? OTel.tracerProvider().getTracer('genkit-dart')
      : OTelAPI.tracerProvider().getTracer('genkit-dart');
}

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
