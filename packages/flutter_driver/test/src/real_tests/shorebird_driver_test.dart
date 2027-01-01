// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:ui' show FrameCallback, PlatformDispatcher;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_driver/shorebird_driver.dart';
import 'package:flutter_driver/src/extension/shorebird_driver_handler.dart';
import 'package:flutter_driver/src/extension/shorebird_screen_text.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Frames are drawn as they are in a running app, not when the test says.
  LiveTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive
    ..shouldPropagateDevicePointerEvents = true;

  setUpAll(registerShorebirdDriver);

  Future<Map<String, dynamic>> send(Map<String, String> params) =>
      shorebirdDriverHandler.call(params);

  Future<void> ok(Map<String, String> params) async {
    expect(await send(params), containsPair('isError', false));
  }

  Future<List<String>> screen() async {
    final Map<String, dynamic> result = await send(<String, String>{'command': 'get_screen_text'});
    expect(result['isError'], false, reason: '$result');
    return const LineSplitter().convert(
      (result['response'] as Map<String, dynamic>)['text'] as String,
    );
  }

  const tapField = <String, String>{'command': 'tap', 'finderType': 'ByType', 'type': 'TextField'};

  test('an engine with no UI says so', () async {
    await expectLater(screenText(), throwsA(isStateError));
  });

  testWidgets('prints the screen as text', semanticsEnabled: false, (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          appBar: AppBar(title: const Text('Settings')),
          body: ListView(
            children: <Widget>[
              const TextField(decoration: InputDecoration(labelText: 'Name')),
              SwitchListTile(title: const Text('Dark'), value: true, onChanged: (_) {}),
              CheckboxListTile(title: const Text('Beta'), value: false, onChanged: (_) {}),
              const ElevatedButton(onPressed: null, child: Text('Save')),
              const Text('Say "hi"'),
              for (int i = 0; i < 50; i++) ListTile(title: Text('Row $i')),
            ],
          ),
        ),
      ),
    );
    final List<String> lines = await screen();
    expect(
      lines,
      containsAllInOrder(<Matcher>[
        equals('header "Settings"'),
        equals('scrolls down'),
        equals('  text field "Name"'),
        equals('  switch "Dark" on'),
        equals('  checkbox "Beta" off'),
        equals('  button "Save" disabled'),
        equals(r'  "Say \"hi\""'),
        equals('  "Row 0"'),
      ]),
    );
    expect(lines, isNot(contains(contains('Row 49'))));
    expect(tester.binding.semanticsEnabled, isFalse, reason: 'left on after reading');
  });

  testWidgets('types into the focused field as a keyboard would', (WidgetTester tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final changes = <String>[];
    String? submitted;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: TextField(
            controller: controller,
            inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
            onChanged: changes.add,
            onSubmitted: (String value) => submitted = value,
          ),
        ),
      ),
    );
    await ok(tapField);
    await ok(<String, String>{'command': 'enter_text', 'text': '12ab3'});
    expect(controller.text, '123');
    expect(changes, <String>['123']);
    await ok(<String, String>{'command': 'send_text_input_action', 'action': 'done'});
    expect(submitted, '123');
  });

  testWidgets('says so when there is no field to type into', (WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: Text('Hi')));
    final Map<String, dynamic> result = await send(<String, String>{
      'command': 'enter_text',
      'text': 'x',
    });
    expect(result['isError'], true);
    expect(result['response'], contains('No text field has focus. Tap one first.'));
  });

  testWidgets('taps in an app that never goes idle', (WidgetTester tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: <Widget>[
            const CircularProgressIndicator(),
            ElevatedButton(onPressed: () => taps++, child: const Text('Go')),
          ],
        ),
      ),
    );
    await ok(<String, String>{'command': 'tap', 'finderType': 'ByText', 'text': 'Go'});
    expect(taps, 1);
  });

  testWidgets('taps what the screen text names, with semantics off', semanticsEnabled: false, (
    WidgetTester tester,
  ) async {
    final taps = <String>[];
    final link = TapGestureRecognizer()..onTap = () => taps.add('terms');
    addTearDown(link.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: <Widget>[
              ElevatedButton(onPressed: () => taps.add('Go'), child: const Text('Go')),
              ListTile(
                title: const Text('Milk'),
                subtitle: const Text('2 litres'),
                onTap: () => taps.add('Milk'),
              ),
              CheckboxListTile(
                title: const Text('Beta'),
                value: false,
                onChanged: (_) => taps.add('Beta'),
              ),
              const TextField(decoration: InputDecoration(labelText: 'Name')),
              Text.rich(
                TextSpan(
                  text: 'Read the ',
                  children: <InlineSpan>[TextSpan(text: 'terms', recognizer: link)],
                ),
              ),
            ],
          ),
          bottomNavigationBar: NavigationBar(
            onDestinationSelected: (int index) => taps.add('tab $index'),
            destinations: const <Widget>[
              NavigationDestination(icon: Icon(Icons.home), label: 'Home'),
              NavigationDestination(icon: Icon(Icons.map), label: 'Map'),
            ],
          ),
        ),
      ),
    );
    final labels = <String>[
      for (final String line in await screen())
        if (RegExp(r'"(?:[^"\\]|\\.)*"').firstMatch(line) case final Match match)
          jsonDecode(match[0]!) as String,
    ];
    expect(labels, hasLength(8));
    for (final label in labels) {
      await ok(<String, String>{
        'command': 'tap',
        'finderType': 'BySemanticsLabel',
        'label': label,
        'timeout': '5000',
      });
    }
    expect(taps, unorderedEquals(<String>['Go', 'Milk', 'Beta', 'terms', 'tab 0', 'tab 1']));
    expect(tester.binding.semanticsEnabled, isFalse, reason: 'left on after the tap');
  });

  testWidgets('finds by label inside another finder', semanticsEnabled: false, (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Semantics(
          container: true,
          label: 'Box',
          child: const SizedBox(key: ValueKey<String>('in')),
        ),
      ),
    );
    final String box = json.encode(<String, String>{
      'finderType': 'BySemanticsLabel',
      'label': 'Box',
    });
    final String inside = json.encode(<String, String>{
      'finderType': 'ByValueKey',
      'keyValueString': 'in',
      'keyValueType': 'String',
    });
    final String app = json.encode(<String, String>{'finderType': 'ByType', 'type': 'MaterialApp'});
    for (final (String type, String of, String matching) in <(String, String, String)>[
      ('Descendant', box, inside),
      ('Descendant', app, box),
      ('Ancestor', inside, box),
      ('Ancestor', box, app),
    ]) {
      await ok(<String, String>{
        'command': 'waitFor',
        'timeout': '2000',
        'finderType': type,
        'of': of,
        'matching': matching,
        'matchRoot': 'false',
        'firstMatchOnly': 'false',
      });
    }
  });

  testWidgets('a label on screen is not absent', semanticsEnabled: false, (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: Text('Hi')));
    final Map<String, dynamic> result = await send(<String, String>{
      'command': 'waitForAbsent',
      'finderType': 'BySemanticsLabel',
      'label': 'Hi',
      'timeout': '300',
    });
    expect(result['isError'], true);
    expect(result['response'], contains('Timeout'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.binding.semanticsEnabled, isFalse, reason: 'left on after timing out');
  });

  for (final finder in <Map<String, String>>[
    <String, String>{'finderType': 'BySemanticsLabel', 'label': 'Delete'},
    <String, String>{'finderType': 'ByText', 'text': 'Delete'},
  ]) {
    testWidgets(
      'a tap that timed out never lands, ${finder['finderType']}',
      semanticsEnabled: false,
      (WidgetTester tester) async {
        var taps = 0;
        final shown = ValueNotifier<bool>(false);
        addTearDown(shown.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: ValueListenableBuilder<bool>(
              valueListenable: shown,
              builder: (_, bool shown, _) => shown
                  ? ElevatedButton(onPressed: () => taps++, child: const Text('Delete'))
                  : const Text('Hi'),
            ),
          ),
        );
        final Map<String, dynamic> result = await send(<String, String>{
          'command': 'tap',
          'timeout': '300',
          ...finder,
        });
        expect(result['isError'], true);
        expect(result['response'], contains('Timeout'));
        // Not tester.pump: a late tap would throw while one runs, and not land.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(tester.binding.semanticsEnabled, isFalse, reason: 'left on after timing out');

        shown.value = true;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await screen();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(find.text('Delete'), findsOneWidget);
        await ok(<String, String>{'command': 'set_semantics', 'enabled': 'false'});
        expect(taps, 0);
      },
    );
  }

  testWidgets('finds by label in a hidden app whose semantics are on', semanticsEnabled: false, (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: Text('Hi')));
    const find = <String, String>{
      'command': 'waitFor',
      'finderType': 'BySemanticsLabel',
      'label': 'Hi',
      'timeout': '2000',
    };
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await ok(<String, String>{'command': 'set_semantics', 'enabled': 'true'});
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await ok(find);
    await ok(<String, String>{'command': 'set_semantics', 'enabled': 'false'});
    expect((await send(find))['response'], contains('The app is not drawing'));
  });

  group('a tap that timed out never lands,', () {
    const delete = <String, String>{
      'command': 'tap',
      'finderType': 'ByText',
      'text': 'Delete',
      'timeout': '300',
    };
    const deleteByLabel = <String, String>{
      'command': 'tap',
      'finderType': 'BySemanticsLabel',
      'label': 'Delete',
      'timeout': '300',
    };
    late int taps;
    late ValueNotifier<bool> ready;
    Future<void> pump(WidgetTester tester, {required Widget until}) {
      taps = 0;
      ready = ValueNotifier<bool>(false);
      addTearDown(ready.dispose);
      return tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<bool>(
            valueListenable: ready,
            builder: (_, bool ready, _) => ready
                ? ElevatedButton(onPressed: () => taps++, child: const Text('Delete'))
                : until,
          ),
        ),
      );
    }

    testWidgets('beside a command with more time', semanticsEnabled: false, (
      WidgetTester tester,
    ) async {
      await pump(tester, until: const Text('Hi'));
      final Future<Map<String, dynamic>> longer = send(<String, String>{
        ...deleteByLabel,
        'command': 'waitFor',
        'timeout': '3000',
      });
      expect((await send(delete))['isError'], true);
      ready.value = true;
      expect((await longer)['isError'], false);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(taps, 0);
    });

    testWidgets('when frames stall', semanticsEnabled: false, (WidgetTester tester) async {
      await pump(tester, until: const Text('Hi'));
      ready.value = true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // Drop the engine's frames: it draws one when semantics turn on.
      final PlatformDispatcher engine = tester.binding.platformDispatcher;
      final (FrameCallback? begin, VoidCallback? draw) = (engine.onBeginFrame, engine.onDrawFrame);
      void resume() => engine
        ..onBeginFrame = begin
        ..onDrawFrame = draw
        ..scheduleFrame();
      addTearDown(resume);
      engine
        ..onBeginFrame = ((_) {})
        ..onDrawFrame = () {};
      expect((await send(deleteByLabel))['isError'], true);
      resume();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(tester.binding.semanticsEnabled, isFalse);
      expect(taps, 0);
    });

    testWidgets('when frame sync waits for a spinner', (WidgetTester tester) async {
      final spinning = ValueNotifier<bool>(true);
      addTearDown(spinning.dispose);
      await pump(tester, until: const Text('Hi'));
      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: <Widget>[
              ValueListenableBuilder<bool>(
                valueListenable: spinning,
                builder: (_, bool spinning, _) =>
                    spinning ? const CircularProgressIndicator() : const Text('Done'),
              ),
              ElevatedButton(onPressed: () => taps++, child: const Text('Delete')),
            ],
          ),
        ),
      );
      await ok(<String, String>{'command': 'set_frame_sync', 'enabled': 'true'});
      final Map<String, dynamic> result = await send(delete);
      spinning.value = false;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await ok(<String, String>{'command': 'set_frame_sync', 'enabled': 'false'});
      expect(result['isError'], true);
      expect(taps, 0);
    });
  });

  testWidgets('a link is found by label, and tapped only if a finger could', (
    WidgetTester tester,
  ) async {
    var taps = 0;
    final link = TapGestureRecognizer()..onTap = () => taps++;
    addTearDown(link.dispose);
    final Widget text = Text.rich(
      TextSpan(
        text: 'Read the ',
        children: <InlineSpan>[TextSpan(text: 'terms', recognizer: link)],
      ),
    );
    const terms = <String, String>{
      'finderType': 'BySemanticsLabel',
      'label': 'terms',
      'timeout': '300',
    };
    for (final blocked in <Widget>[
      AbsorbPointer(child: text),
      Stack(
        children: <Widget>[
          text,
          Positioned.fill(
            child: GestureDetector(
              onTap: () {},
              child: const ColoredBox(color: Colors.red),
            ),
          ),
        ],
      ),
    ]) {
      await tester.pumpWidget(MaterialApp(home: Center(child: blocked)));
      await ok(<String, String>{'command': 'waitFor', ...terms});
      expect((await send(<String, String>{'command': 'waitForAbsent', ...terms}))['isError'], true);
      expect((await send(<String, String>{'command': 'tap', ...terms}))['isError'], true);
      expect(taps, 0);
    }
    await tester.pumpWidget(MaterialApp(home: Center(child: text)));
    await ok(<String, String>{'command': 'tap', ...terms});
    expect(taps, 1);
  });

  testWidgets(
    'semantics can go on and off beside a link in selectable text',
    semanticsEnabled: false,
    (WidgetTester tester) async {
      final taps = <String>[];
      final link = TapGestureRecognizer()..onTap = () => taps.add('terms');
      addTearDown(link.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: Column(
              children: <Widget>[
                SelectableText.rich(
                  TextSpan(
                    text: 'Read the ',
                    children: <InlineSpan>[TextSpan(text: 'terms', recognizer: link)],
                  ),
                ),
                ElevatedButton(onPressed: () => taps.add('Go'), child: const Text('Go')),
              ],
            ),
          ),
        ),
      );
      for (final label in <String>['Go', 'Go', 'terms', 'terms']) {
        await ok(<String, String>{
          'command': 'tap',
          'finderType': 'BySemanticsLabel',
          'label': label,
          'timeout': '2000',
        });
      }
      expect(taps, <String>['Go', 'Go', 'terms', 'terms']);
    },
  );

  test("an app's own driver takes over", () async {
    final handler = ShorebirdDriverHandler();
    Future<Map<String, dynamic>> answer(String name) async => <String, dynamic>{'by': name};
    expect(handler.takeOver((_) => answer('app')), isFalse, reason: 'nothing to take over');
    expect(handler.register((_) => answer('flutter run')), isTrue);
    expect(handler.register((_) => answer('again')), isFalse);
    expect(handler.takeOver((_) => answer('app')), isTrue);
    expect(await handler.call(<String, String>{}), <String, dynamic>{'by': 'app'});
  });
}
