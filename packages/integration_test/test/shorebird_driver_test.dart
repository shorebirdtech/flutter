// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter_driver/shorebird_driver.dart';
import 'package:flutter_driver/src/extension/shorebird_driver_handler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  // `flutter run -t integration_test/app_test.dart` registers the driver first.
  registerShorebirdDriver();
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('answers the driver in place of the one flutter run registered', (_) async {
    final params = <String, String>{'command': 'get_health'};
    expect(await shorebirdDriverHandler.call(params), await binding.callback(params));
  });
}
