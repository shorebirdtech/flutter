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
import 'package:flutter_test/flutter_test.dart' show Finder, WidgetController;

import 'src/common/deserialization_factory.dart';
import 'src/common/find.dart';
import 'src/common/frame_sync.dart';
import 'src/common/gesture.dart';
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
  /// A future, so commands that overlap at the start share one.
  Future<FlutterDriverExtension>? _extension;

  /// Whether the caller chose a frame sync mode, which then stands.
  bool _callerSetFrameSync = false;

  Future<Map<String, dynamic>> call(Map<String, String> params) async {
    final FlutterDriverExtension extension;
    try {
      extension = await (_extension ??= _create());
    } catch (error) {
      _extension = null;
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

/// Flutter Driver's commands, with two differences.
///
/// Semantics are on while one that finds by semantics label runs, and it finds
/// every name the screen text prints. Without them nothing has a label: a tap
/// would wait until it timed out, and `waitForAbsent` would always succeed.
///
/// A command that times out does nothing more. Flutter Driver's only stops
/// being waited for, so its tap lands whenever the widget does turn up.
class _Extension extends FlutterDriverExtension {
  _Extension({super.commands}) : super(null, false, false);

  /// When the command being started gives up. Read before its first `await`,
  /// so commands that overlap each see their own.
  _Deadline? _deadline;

  /// As the caller last set it: the mixin's own is private.
  bool _frameSync = true;

  @override
  Future<Result> handleCommand(
    Command command,
    WidgetController prober,
    CreateFinderFactory finderFactory,
  ) {
    if (command is SetFrameSync) {
      _frameSync = command.enabled;
    }
    final Duration? timeout = command.timeout;
    final _Deadline? deadline = timeout == null ? null : _Deadline(timeout);
    Future<Result> start() {
      _deadline = deadline;
      return super.handleCommand(command, prober, finderFactory);
    }

    Future<Result> run() {
      final Future<Result> result = switch (command) {
        Tap(finder: final BySemanticsLabel finder) => _tapLabel(finder, prober, start, deadline),
        _ => start(),
      };
      return deadline == null ? result : result.timeout(deadline.left);
    }

    return command is CommandWithTarget && _findsByLabel(command.finder)
        ? withSemantics(run, reuseBuilt: true)
        : run();
  }

  @override
  Finder createFinder(SerializableFinder finder) =>
      finder is BySemanticsLabel ? findByScreenLabel(finder.label) : super.createFinder(finder);

  /// Taps with [tapWidget], unless it's a part of a widget that has the label,
  /// such as a link in a paragraph: the widget's middle may not be the link.
  Future<Result> _tapLabel(
    BySemanticsLabel finder,
    WidgetController prober,
    Future<Result> Function() tapWidget,
    _Deadline? deadline,
  ) async {
    final Finder named = createFinder(finder);
    var parts = <LabeledPart>[];
    await _waitUntil(() {
      final Iterable<Element> elements = named.evaluate();
      parts = <LabeledPart>[
        for (final Element element in elements) ...labeledParts(element, finder.label),
      ];
      return elements.isNotEmpty && (parts.isEmpty || parts.any((part) => part.isHitTestable));
    }, deadline);
    if (parts.isEmpty) {
      return tapWidget();
    }
    if (parts.length > 1 || named.evaluate().length > 1) {
      throw StateError('More than one thing on screen has the label "${finder.label}".');
    }
    final LabeledPart part = parts.single;
    // A link that wraps may not be under its own middle, so no pointer here.
    if (!part.performTap()) {
      await prober.tapAt(part.center);
    }
    return Result.empty;
  }

  @override
  Future<Finder> waitForElement(Finder finder) async {
    final _Deadline? deadline = _deadline;
    bool isIdle() => !_frameSync || SchedulerBinding.instance.transientCallbackCount == 0;
    await _waitUntil(isIdle, deadline);
    await _waitUntil(() => finder.evaluate().isNotEmpty, deadline);
    await _waitUntil(isIdle, deadline);
    return finder;
  }

  /// Checks [condition] now and after each frame the app draws. Throws once
  /// [deadline] has passed, even if [condition] now holds.
  Future<void> _waitUntil(bool Function() condition, _Deadline? deadline) async {
    while (true) {
      if (deadline != null && deadline.left == Duration.zero) {
        throw TimeoutException(null, deadline.limit);
      }
      if (condition()) {
        return;
      }
      final frame = Completer<void>();
      SchedulerBinding.instance.addPostFrameCallback((_) => frame.complete());
      await (deadline == null ? frame.future : frame.future.timeout(deadline.left));
    }
  }
}

class _Deadline {
  _Deadline(this.limit);

  final Duration limit;
  final Stopwatch _waited = Stopwatch()..start();

  Duration get left {
    final Duration left = limit - _waited.elapsed;
    return left.isNegative ? Duration.zero : left;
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
