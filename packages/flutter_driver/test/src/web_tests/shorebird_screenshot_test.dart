// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

@TestOn('chrome')
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_driver/src/extension/extension.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('takes a PNG screenshot', (WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    final extension = FlutterDriverExtension(null, false, false);
    final Map<String, dynamic>? result = await tester.runAsync(
      () => extension.call(<String, String>{'command': 'screenshot', 'format': '4'}),
    );
    expect(result, containsPair('isError', false));
  });
}
