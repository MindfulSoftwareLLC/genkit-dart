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
import 'package:genkit/genkit.dart';
import 'package:test/test.dart';
import '../test_util.dart';

void main() {
  group('Instrumentation with nested spans', () {
    late TextExporter exporter;
    late SimpleSpanProcessor processor;
    late Genkit genkit;

    setUp(() async {
      // Reset OTel between tests so each test starts with a clean
      // tracer-provider state, then wire a fresh in-memory exporter.
      // `OTel.reset` is async — it shuts down processors and waits a
      // tick for resources to be released — so this must be awaited
      // before any subsequent OTel calls or the new processor would
      // attach to the about-to-be-discarded noop wrapper.
      //
      // `runInNewSpan` resolves its tracer per call, so it picks up
      // whichever provider is installed by the re-initialization below.
      await OTel.reset();

      exporter = TextExporter();
      processor = SimpleSpanProcessor(exporter);
      // Re-initialize rather than attaching to `OTel.tracerProvider()`:
      // after a reset the SDK is down again, and its provider throws
      // until `initialize` has run.
      await OTel.initialize(
        serviceName: 'genkit-instrumentation-test',
        spanProcessor: processor,
      );

      genkit = Genkit();
    });

    tearDown(() async {
      await processor.shutdown();
    });

    test(
      'should create nested spans with correct parent-child relationship',
      () async {
        final childFlow = genkit.defineFlow(
          name: 'childFlow',
          fn: (String input, context) async {
            return 'Hello, $input!';
          },
        );

        final parentFlow = genkit.defineFlow(
          name: 'parentFlow',
          fn: (String input, context) async {
            return await childFlow(input);
          },
        );

        await parentFlow('World');

        // Force flush to ensure spans are exported
        await processor.forceFlush();

        final spans = exporter.spans;
        expect(spans.length, 2);

        final parentSpan = spans.firstWhere((s) => s.name == 'parentFlow');
        final childSpan = spans.firstWhere((s) => s.name == 'childFlow');

        // Verify the parent-child relationship
        expect(
          childSpan.spanContext.parentSpanId,
          parentSpan.spanContext.spanId,
        );
        expect(parentSpan.spanContext.parentSpanId?.isValid, isFalse);
      },
    );
  });
}
