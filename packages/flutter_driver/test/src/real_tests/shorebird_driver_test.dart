// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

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
