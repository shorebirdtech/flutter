// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

/// Answers one driver command.
typedef DriverHandler = Future<Map<String, dynamic>> Function(Map<String, String> params);

/// Shorebird: who answers `ext.flutter.driver`, which can be registered only
/// once in an isolate.
final ShorebirdDriverHandler shorebirdDriverHandler = ShorebirdDriverHandler();

/// See [shorebirdDriverHandler].
class ShorebirdDriverHandler {
  DriverHandler? _handler;

  /// Makes [handler] answer, unless something already does.
  bool register(DriverHandler handler) {
    if (_handler != null) {
      return false;
    }
    _handler = handler;
    return true;
  }

  /// Makes [handler] answer in place of the one `flutter run` registered, for
  /// an app that calls `enableFlutterDriverExtension` itself. False if there
  /// was none, and the caller registers the extension.
  bool takeOver(DriverHandler handler) {
    if (_handler == null) {
      return false;
    }
    _handler = handler;
    return true;
  }

  /// Answers [params] with the current handler.
  Future<Map<String, dynamic>> call(Map<String, String> params) => _handler!(params);
}
