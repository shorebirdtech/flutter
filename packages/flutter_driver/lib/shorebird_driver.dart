// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// FlutterDriverExtension is this package's own class.
// ignore_for_file: invalid_use_of_visible_for_testing_member

/// Shorebird: Flutter Driver for an app that doesn't ask for it.
///
/// `flutter run` calls [registerShorebirdDriver] from the entry point it
/// generates, before the app's `main`. Apps never import this.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ui' show RootIsolateToken;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show TextInputAction;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart' show WidgetController;

import 'src/common/deserialization_factory.dart';
import 'src/common/find.dart';
import 'src/common/handler_factory.dart';
import 'src/common/message.dart';
import 'src/common/text.dart';
import 'src/common/text_input_action.dart' as driver;
import 'src/extension/_extension_io.dart'
    if (dart.library.js_interop) 'src/extension/_extension_web.dart';
import 'src/extension/extension.dart';
import 'src/extension/shorebird_driver_handler.dart';
import 'src/extension/shorebird_screen_text.dart';

/// Registers `ext.flutter.driver` without creating a binding, so the app is
/// free to create its own, in its own zone.
///
/// Does nothing in release mode or off the root isolate.
void registerShorebirdDriver() {
  if (kReleaseMode || (!kIsWeb && RootIsolateToken.instance == null)) {
    return;
  }
  final driver = _ShorebirdDriver();
  if (!shorebirdDriverHandler.register(driver.call)) {
    return;
  }
  // An app's own driver, if it enables one, doesn't know this command.
  Future<Map<String, dynamic>> answer(Map<String, String> params) =>
      params['command'] == ScreenTextCommand.kind
      ? driver.call(params)
      : shorebirdDriverHandler.call(params);
  developer.registerExtension('ext.flutter.driver', (
    String method,
    Map<String, String> params,
  ) async {
    // As BindingBase does: don't run in the middle of a frame.
    await Future<void>.delayed(Duration.zero);
    final Map<String, dynamic> result = await answer(params);
    return developer.ServiceExtensionResponse.result(
      json.encode(<String, dynamic>{...result, 'type': '_extensionType', 'method': method}),
    );
  });
  if (kIsWeb) {
    registerWebServiceExtension(answer);
  }
}

class _ShorebirdDriver {
  FlutterDriverExtension? _extension;

  /// Whether the caller chose a frame sync mode, which then stands.
  bool _callerSetFrameSync = false;

  Future<Map<String, dynamic>> call(Map<String, String> params) async {
    final FlutterDriverExtension extension;
    try {
      extension = _extension ??= await _create();
    } catch (error) {
      return <String, dynamic>{
        'isError': true,
        'response': 'The app has not started its UI yet (no runApp call so far): $error',
      };
    }
    if (params['command'] == 'set_frame_sync') {
      _callerSetFrameSync = true;
    } else if (!_callerSetFrameSync) {
      await _settle();
    }
    return extension.call(params);
  }

  Future<FlutterDriverExtension> _create() async {
    // Text entry emulation needs a test binding; the commands below type into
    // the focused field instead, which leaves the real keyboard working.
    final extension = _Extension(
      commands: <CommandExtension>[
        _EnterText(),
        _SendTextInputAction(),
        _SetTextEntryEmulation(),
        ScreenTextCommand(),
      ],
    );
    // Frame sync waits for animations to end, so one spinner hangs every
    // command. [_settle] waits too, but gives up.
    await extension.call(<String, String>{'command': 'set_frame_sync', 'enabled': 'false'});
    return extension;
  }

  /// Waits for animations, such as a page transition, to end: a tap on a
  /// moving widget misses. An app that never goes idle is used as it is.
  Future<void> _settle() async {
    const limit = Duration(seconds: 1);
    final waited = Stopwatch()..start();
    final SchedulerBinding scheduler = SchedulerBinding.instance;
    while (scheduler.framesEnabled &&
        (scheduler.transientCallbackCount > 0 || scheduler.hasScheduledFrame) &&
        waited.elapsed < limit) {
      // Frames stop if the app is hidden meanwhile.
      await scheduler.endOfFrame.timeout(limit - waited.elapsed, onTimeout: () {});
    }
  }
}

/// Flutter Driver's commands, with semantics on while one that finds by
/// semantics label runs. Without them nothing has a label: a tap would wait
/// until it timed out, and `waitForAbsent` would always succeed.
class _Extension extends FlutterDriverExtension {
  _Extension({super.commands}) : super(null, false, false);

  @override
  Future<Result> handleCommand(
    Command command,
    WidgetController prober,
    CreateFinderFactory finderFactory,
  ) {
    Future<Result> run() => super.handleCommand(command, prober, finderFactory);
    return command is CommandWithTarget && _findsByLabel(command.finder)
        ? withSemantics(run)
        : run();
  }
}

bool _findsByLabel(SerializableFinder finder) => switch (finder) {
  BySemanticsLabel() => true,
  Ancestor(:final of, :final matching) ||
  Descendant(:final of, :final matching) => _findsByLabel(of) || _findsByLabel(matching),
  _ => false,
};

EditableTextState _focusedField() {
  final EditableTextState? field = FocusManager.instance.primaryFocus?.context
      ?.findAncestorStateOfType<EditableTextState>();
  if (field == null) {
    throw StateError('No text field has focus. Tap one first.');
  }
  return field;
}

class _EnterText extends CommandExtension {
  @override
  String get commandKind => 'enter_text';

  @override
  Command deserialize(
    Map<String, String> params,
    DeserializeFinderFactory finderFactory,
    DeserializeCommandFactory commandFactory,
  ) => EnterText.deserialize(params);

  @override
  Future<Result> call(
    Command command,
    WidgetController prober,
    CreateFinderFactory finderFactory,
    CommandHandlerFactory handlerFactory,
  ) async {
    final EditableTextState field = _focusedField();
    if (field.widget.readOnly) {
      throw StateError('The focused text field is read-only.');
    }
    final String text = (command as EnterText).text;
    field.userUpdateTextEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      ),
      SelectionChangedCause.keyboard,
    );
    return Result.empty;
  }
}

class _SendTextInputAction extends CommandExtension {
  @override
  String get commandKind => 'send_text_input_action';

  @override
  Command deserialize(
    Map<String, String> params,
    DeserializeFinderFactory finderFactory,
    DeserializeCommandFactory commandFactory,
  ) => driver.SendTextInputAction.deserialize(params);

  @override
  Future<Result> call(
    Command command,
    WidgetController prober,
    CreateFinderFactory finderFactory,
    CommandHandlerFactory handlerFactory,
  ) async {
    final int index = (command as driver.SendTextInputAction).textInputAction.index;
    _focusedField().performAction(TextInputAction.values[index]);
    return Result.empty;
  }
}

/// Accepted and ignored: `enter_text` here works with or without emulation.
class _SetTextEntryEmulation extends CommandExtension {
  @override
  String get commandKind => 'set_text_entry_emulation';

  @override
  Command deserialize(
    Map<String, String> params,
    DeserializeFinderFactory finderFactory,
    DeserializeCommandFactory commandFactory,
  ) => SetTextEntryEmulation.deserialize(params);

  @override
  Future<Result> call(
    Command command,
    WidgetController prober,
    CreateFinderFactory finderFactory,
    CommandHandlerFactory handlerFactory,
  ) async => Result.empty;
}
