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

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:logging/logging.dart';

final _logger = Logger('CollectorHttpExporter');

/// Wires up a span exporter that pushes traces to the Genkit dev UI's
/// collector endpoint at `$baseUrl/api/otlp/...`.
///
/// Uses Dartastic's built-in OTLP/HTTP-JSON exporter — Dartastic ships
/// proto3-JSON-encoded OTLP on every signal natively (`OtlpHttpProtocol.httpJson`),
/// so Genkit no longer needs a hand-rolled `CollectorHttpExporter` to
/// produce the JSON wire format the dev UI expects. Spans are wrapped
/// in [SimpleSpanProcessor] (export-on-end, no batching) to match the
/// dev UI's expectation of near-real-time visibility.
///
/// If the host application has already called `OTel.initialize` —
/// e.g. it has its own primary OTLP exporter pointing at a production
/// collector — the Genkit dev UI exporter is *added* alongside the
/// existing processors via `tracerProvider.addSpanProcessor(...)`.
/// Both exporters fire on each span.
///
/// If no host has called `OTel.initialize`, this function bootstraps
/// OTel itself with the Genkit dev UI exporter as the sole span
/// processor. `OTel.initialize` is fire-and-forget here (its returned
/// Future is intentionally not awaited) — by the time the next span
/// is created, init has completed. The late-binding proxy returned by
/// `OTel.tracerProvider()` survives this transition, so any tracer
/// captured at module load (`final _tracer = OTel.tracerProvider().getTracer(...)`)
/// keeps working.
void setupExporter(String baseUrl) {
  try {
    // The OTLP exporter ALWAYS suffixes `/v1/traces` (per the OTLP
    // spec). The Genkit dev UI's collector endpoint is `$baseUrl/api/otlp`,
    // so pass the endpoint already terminated with `/v1/traces` and
    // Dartastic leaves it alone. If the dev UI grows to also accept
    // the non-suffixed path, the trailing `/v1/traces` can be dropped.
    final exporter = OtlpHttpSpanExporter(
      OtlpHttpExporterConfig(
        endpoint: '$baseUrl/api/otlp/v1/traces',
        protocol: OtlpHttpProtocol.httpJson,
      ),
    );
    final processor = SimpleSpanProcessor(exporter);
    // Has the host already initialized the SDK?
    //
    // A non-null factory is not the answer: the API installs a NO-OP
    // factory lazily, so one exists as soon as any API-only code runs.
    // `OTel.initialize` upgrades that no-op to a real SDK factory, and
    // its own double-init guard distinguishes them with exactly this
    // test. Asking the same question the same way keeps this on
    // published API -- `OTel.isInitialized` is not in the SDK and is not
    // planned.
    final factory = OTelFactory.otelFactory;
    final hostInitialized = factory != null && !factory.isAPIFactory;
    if (hostInitialized) {
      OTel.tracerProvider().addSpanProcessor(processor);
    } else {
      OTel.initialize(
        serviceName: 'genkit-dart',
        endpoint: '$baseUrl/api/otlp',
        spanProcessor: processor,
      );
    }
  } catch (e, stackTrace) {
    _logger.warning(
      'Failed to configure telemetry exporter: $e',
      e,
      stackTrace,
    );
  }
}
