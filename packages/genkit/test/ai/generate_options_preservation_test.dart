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

import 'package:genkit/genkit.dart';
import 'package:genkit/src/ai/formatters/formatters.dart';
import 'package:genkit/src/ai/generate_middleware.dart';
import 'package:test/test.dart';

class _CaptureMiddleware extends GenerateMiddleware {
  final List<GenerateActionOptions> capturedOptions;
  _CaptureMiddleware(this.capturedOptions);

  @override
  Future<GenerateResponseHelper> generate(
    GenerateTurnState envelope,
    ActionFnArg<ModelResponseChunk, GenerateActionOptions, void> ctx,
    Future<GenerateResponseHelper> Function(
      GenerateTurnState envelope,
      ActionFnArg<ModelResponseChunk, GenerateActionOptions, void> ctx,
    )
    next,
  ) async {
    capturedOptions.add(envelope.request);
    return next(envelope, ctx);
  }
}

void main() {
  group('Issue 243 Fix Verification', () {
    late Genkit genkit;

    setUp(() {
      genkit = Genkit(isDevEnv: false);
    });

    tearDown(() async {
      await genkit.shutdown();
    });

    test('applyFormat should preserve resources', () {
      final request = GenerateActionOptions(
        messages: [
          Message(
            role: Role.user,
            content: [TextPart(text: 'hi')],
          ),
        ],
        resources: ['res1'],
      );

      final result = applyFormat(request, null);

      expect(result.resources, contains('res1'));
    });

    test('multi-turn generation should preserve resources', () async {
      genkit.defineModel(
        name: 'multiTurnModel',
        fn: (req, ctx) async {
          return ModelResponse(
            finishReason: req.messages.length < 3
                ? FinishReason.other
                : FinishReason.stop,
            message: Message(
              role: Role.model,
              content: req.messages.length < 3
                  ? [
                      ToolRequestPart(
                        toolRequest: ToolRequest(
                          name: 'myTool',
                          input: {'foo': 'bar'},
                          ref: '123',
                        ),
                      ),
                    ]
                  : [TextPart(text: 'done')],
            ),
          );
        },
      );

      genkit.defineTool(
        name: 'myTool',
        description: 'a tool',
        fn: (input, ctx) async => 'tool output',
      );

      final capturedOptions = <GenerateActionOptions>[];
      final middleware = defineMiddleware(
        name: 'captureOptions',
        create: ([config]) => _CaptureMiddleware(capturedOptions),
      );
      genkit.registry.registerValue('middleware', middleware.name, middleware);

      await genkit.generate(
        model: modelRef('multiTurnModel'),
        prompt: 'hi',
        resources: ['res1'],
        use: [middlewareRef(name: 'captureOptions')],
        toolNames: ['myTool'],
      );

      expect(capturedOptions.length, greaterThan(1));
      for (var i = 0; i < capturedOptions.length; i++) {
        expect(
          capturedOptions[i].resources,
          contains('res1'),
          reason: 'Turn $i missing resource',
        );
      }
    });

    test('resume flow should preserve docs, resources, and stepName', () async {
      final capturedOptions = <GenerateActionOptions>[];
      final middleware = defineMiddleware(
        name: 'captureOptionsResume',
        create: ([config]) => _CaptureMiddleware(capturedOptions),
      );
      genkit.registry.registerValue('middleware', middleware.name, middleware);

      genkit.defineModel(
        name: 'resumeModel',
        fn: (req, ctx) async {
          if (req.messages.any((m) => m.content.any((p) => p.isToolResponse))) {
            return ModelResponse(
              finishReason: FinishReason.stop,
              message: Message(
                role: Role.model,
                content: [TextPart(text: 'resumed')],
              ),
            );
          }

          return ModelResponse(
            finishReason: FinishReason.other,
            message: Message(
              role: Role.model,
              content: [
                ToolRequestPart(
                  toolRequest: ToolRequest(
                    name: 'interruptTool',
                    input: {'foo': 'bar'},
                    ref: '123',
                  ),
                ),
              ],
            ),
          );
        },
      );

      genkit.defineTool(
        name: 'interruptTool',
        description: 'interrupts',
        fn: (input, ctx) async {
          throw ToolInterruptException('interrupt');
        },
      );

      final response1 = await genkit.generate(
        model: modelRef('resumeModel'),
        prompt: 'hi',
        docs: [
          DocumentData(content: [TextPart(text: 'doc1')]),
        ],
        resources: ['res1'],
        stepName: 'myStep',
        use: [middlewareRef(name: 'captureOptionsResume')],
        toolNames: ['interruptTool'],
      );

      expect(response1.interrupts, isNotEmpty);
      expect(capturedOptions.last.docs?.first.content.first.text, 'doc1');
      expect(capturedOptions.last.resources, contains('res1'));
      expect(capturedOptions.last.stepName, 'myStep');

      capturedOptions.clear();

      await genkit.generate(
        model: modelRef('resumeModel'),
        prompt: 'hi',
        interruptRespond: [
          InterruptResponse(response1.interrupts.first, 'resumed output'),
        ],
        docs: [
          DocumentData(content: [TextPart(text: 'doc1')]),
        ],
        resources: ['res1'],
        stepName: 'myStep',
        use: [middlewareRef(name: 'captureOptionsResume')],
        toolNames: ['interruptTool'],
      );

      expect(
        capturedOptions.any((o) => o.resume?.respond?.isNotEmpty ?? false),
        isTrue,
      );
      final resumedOption = capturedOptions.firstWhere(
        (o) => o.resume?.respond?.isNotEmpty ?? false,
      );

      expect(
        resumedOption.docs?.first.content.first.text,
        'doc1',
        reason: 'Docs lost on resume',
      );
      expect(
        resumedOption.resources,
        contains('res1'),
        reason: 'Resources lost on resume',
      );
      expect(
        resumedOption.stepName,
        'myStep',
        reason: 'StepName lost on resume',
      );
    });

    test('generate should preserve middleware (use) in options', () async {
      final capturedOptions = <GenerateActionOptions>[];
      final middleware = defineMiddleware(
        name: 'captureOptionsMiddleware',
        create: ([config]) => _CaptureMiddleware(capturedOptions),
      );
      genkit.registry.registerValue('middleware', middleware.name, middleware);

      genkit.defineModel(
        name: 'simpleModel',
        fn: (req, ctx) async => ModelResponse(
          finishReason: FinishReason.stop,
          message: Message(
            role: Role.model,
            content: [TextPart(text: 'ok')],
          ),
        ),
      );

      await genkit.generate(
        model: modelRef('simpleModel'),
        prompt: 'hi',
        use: [middlewareRef(name: 'captureOptionsMiddleware')],
      );

      expect(capturedOptions.last.use, isNotEmpty);
      expect(capturedOptions.last.use!.first.name, 'captureOptionsMiddleware');
    });

    test(
      'generate action should resolve middleware from options.use',
      () async {
        final capturedOptions = <GenerateActionOptions>[];
        final middleware = defineMiddleware(
          name: 'captureOptionsAction',
          create: ([config]) => _CaptureMiddleware(capturedOptions),
        );
        genkit.registry.registerValue(
          'middleware',
          middleware.name,
          middleware,
        );

        genkit.defineModel(
          name: 'simpleModelAction',
          fn: (req, ctx) async => ModelResponse(
            finishReason: FinishReason.stop,
            message: Message(
              role: Role.model,
              content: [TextPart(text: 'ok')],
            ),
          ),
        );

        final generateAction = (await genkit.registry.lookupAction(
          'util',
          'generate',
        ))!;

        await generateAction(
          GenerateActionOptions(
            model: 'simpleModelAction',
            messages: [
              Message(
                role: Role.user,
                content: [TextPart(text: 'hi')],
              ),
            ],
            use: [MiddlewareRef(name: 'captureOptionsAction')],
          ),
        );

        expect(capturedOptions, isNotEmpty);
        expect(capturedOptions.first.use, isNotEmpty);
        expect(capturedOptions.first.use!.first.name, 'captureOptionsAction');
      },
    );
  });
}
