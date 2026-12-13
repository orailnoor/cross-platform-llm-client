import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/utils/artifact_parser.dart';
import 'package:privatelm/widgets/artifact_card.dart';

void main() {
  testWidgets('artifact card shows a header, code view and run affordance',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ArtifactCard(
          artifact: const Artifact(
            language: 'html',
            code: '<h1>Hello</h1>',
          ),
          messageId: 'message-1',
        ),
      ),
    ));

    expect(find.text('HTML artifact'), findsOneWidget);
    expect(find.text('Run artifact'), findsOneWidget);
    expect(find.text('<h1>Hello</h1>'), findsNothing);

    // Toggle to the code view.
    await tester.tap(find.byIcon(Icons.code_rounded));
    await tester.pump();
    expect(find.text('<h1>Hello</h1>'), findsOneWidget);

    // Back to the preview placeholder.
    await tester.tap(find.byIcon(Icons.visibility_rounded));
    await tester.pump();
    expect(find.text('Run artifact'), findsOneWidget);
  });

  testWidgets('js artifacts are labelled JavaScript', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ArtifactCard(
          artifact: const Artifact(language: 'js', code: 'console.log(1)'),
          messageId: 'message-2',
        ),
      ),
    ));
    expect(find.text('JavaScript artifact'), findsOneWidget);
  });
}
