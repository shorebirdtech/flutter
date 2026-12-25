// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:flutter/widgets.dart';
import 'package:flutter_driver/driver_extension.dart';
import 'package:flutter_driver/shorebird_driver.dart';
import 'package:flutter_driver/src/extension/shorebird_driver_handler.dart';
import 'package:flutter_test/flutter_test.dart';

// In its own file: a process has one binding, and here it must be the driver's.
void main() {
  test('an app that enables the driver itself starts, and answers', () async {
    registerShorebirdDriver();
    enableFlutterDriverExtension(handler: (String? message) async => 'app: $message');
    runApp(const SizedBox());
    final Map<String, dynamic> result = await shorebirdDriverHandler.call(<String, String>{
      'command': 'request_data',
      'message': 'hi',
    });
    expect(result, <String, dynamic>{
      'isError': false,
      'response': <String, dynamic>{'message': 'app: hi'},
    });
  });
}
