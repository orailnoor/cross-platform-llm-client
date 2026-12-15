import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:privatelm/services/agent_webview_service.dart';

/// The agent WebView is a platform view: it may only be mounted once. Two
/// hosts mounted at the same time (e.g. two tabs kept alive in an
/// IndexedStack) used to corrupt the element tree and hit Flutter's
/// `_dependents.isEmpty` assertion.
void main() {
  testWidgets('only one host mounts the agent WebView', (tester) async {
    final service = AgentWebviewService();

    Widget host() => Builder(builder: (context) => service.buildView(context));

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(children: [
          Expanded(child: host()),
          Expanded(child: host()),
        ]),
      ),
    ));

    expect(find.textContaining('already open in another tab'), findsOneWidget);
    expect(find.textContaining('WebView is not available'), findsOneWidget);
  });

  testWidgets('the mount is released when its host goes away',
      (tester) async {
    final service = AgentWebviewService();
    Widget host() => Builder(builder: (context) => service.buildView(context));

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: host()),
    ));
    expect(find.textContaining('already open in another tab'), findsNothing);

    // Replace the host (disposes the old one), then mount a fresh host: the
    // lease must have been released, so it renders the WebView again.
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SizedBox.shrink()),
    ));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: host()),
    ));
    expect(find.textContaining('already open in another tab'), findsNothing);
    expect(find.textContaining('WebView is not available'), findsOneWidget);
  });
}
