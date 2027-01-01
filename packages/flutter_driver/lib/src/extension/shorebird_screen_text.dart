// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:ui' show CheckedState, Tristate;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart' show Element, RenderObjectElement, View, WidgetsBinding;
import 'package:flutter_test/flutter_test.dart' show Finder, WidgetController, find;

import '../common/deserialization_factory.dart';
import '../common/handler_factory.dart';
import '../common/message.dart';
import 'extension.dart';

/// Shorebird: the `get_screen_text` driver command, what's on screen as text.
class ScreenTextCommand extends CommandExtension {
  /// The command's name on the wire.
  static const kind = 'get_screen_text';

  @override
  String get commandKind => kind;

  @override
  Command deserialize(
    Map<String, String> params,
    DeserializeFinderFactory finderFactory,
    DeserializeCommandFactory commandFactory,
  ) => _GetScreenText.deserialize(params);

  @override
  Future<Result> call(
    Command command,
    WidgetController prober,
    CreateFinderFactory finderFactory,
    CommandHandlerFactory handlerFactory,
  ) async => _ScreenTextResult(await screenText());
}

class _GetScreenText extends Command {
  _GetScreenText.deserialize(super.json) : super.deserialize();

  @override
  String get kind => ScreenTextCommand.kind;
}

class _ScreenTextResult extends Result {
  const _ScreenTextResult(this.text);

  final String text;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'text': text};
}

const _notDrawing =
    'The app is not drawing: it is hidden, covered or in the background. Bring it to the front.';

/// What's on screen, one line for each thing a screen reader would stop at,
/// in reading order, indented under what contains it.
Future<String> screenText() => withSemantics(() async {
  final lines = <String>[];
  for (final RenderView view in RendererBinding.instance.renderViews) {
    final SemanticsNode? root = view.owner?.semanticsOwner?.rootSemanticsNode;
    if (root != null) {
      _describe(root, 0, lines);
    }
  }
  return lines.isEmpty ? '(nothing on screen has a label or an action)' : lines.join('\n');
});

/// Runs [body] with semantics on and built, and lets go of them after.
///
/// Throws if the app draws no frames, as when it's hidden or its window is
/// covered: semantics are built at the end of one. With [reuseBuilt], ones
/// that were on already will do, and no frame is needed.
Future<T> withSemantics<T>(Future<T> Function() body, {bool reuseBuilt = false}) async {
  // Only debug mode asserts this, and an app can run an engine with no UI.
  if (!WidgetsBinding.instance.isRootWidgetAttached) {
    throw StateError('This engine shows no UI: runApp has not been called.');
  }
  final bool built =
      reuseBuilt &&
      RendererBinding.instance.renderViews.every(
        (RenderView view) => view.owner?.semanticsOwner?.rootSemanticsNode != null,
      );
  if (!built && !SchedulerBinding.instance.framesEnabled) {
    throw StateError(_notDrawing);
  }
  final SemanticsHandle handle = SemanticsBinding.instance.ensureSemantics();
  try {
    if (!built) {
      SchedulerBinding.instance.scheduleFrame();
      await SchedulerBinding.instance.endOfFrame.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError(_notDrawing),
      );
    }
    return await body();
  } finally {
    handle.dispose();
  }
}

bool _matches(Pattern label, String name) => label is RegExp ? label.hasMatch(name) : label == name;

/// Finds the widget that has [label], or one with a part that has it. See
/// [labeledParts]. Semantics must be on.
Finder findByScreenLabel(Pattern label) => find.byElementPredicate((Element element) {
  if (element is! RenderObjectElement) {
    return false;
  }
  final String? name = element.renderObject.debugSemantics?.label;
  return name != null && (_matches(label, name) || labeledParts(element, label).isNotEmpty);
}, description: 'widget with semantic label "$label"');

/// The parts of [element] that have [label] and are no widget of their own,
/// such as a link in a paragraph.
List<LabeledPart> labeledParts(Element element, Pattern label) {
  final RenderObject? owner = element.renderObject;
  final SemanticsNode? node = owner?.debugSemantics;
  final parts = <LabeledPart>[];
  if (owner is RenderBox && node != null && !node.isPartOfNodeMerging) {
    node.visitChildren((SemanticsNode child) {
      if (_matches(label, child.label) &&
          !child.isInvisible &&
          !child.flagsCollection.isHidden &&
          !_hasOwnWidget(child, owner)) {
        parts.add(LabeledPart._(element, owner, child));
      }
      return true;
    });
  }
  return parts;
}

bool _hasOwnWidget(SemanticsNode node, RenderObject ancestor) {
  var found = false;
  ancestor.visitChildren((RenderObject child) {
    found = found || child.debugSemantics == node || _hasOwnWidget(node, child);
  });
  return found;
}

/// See [labeledParts].
class LabeledPart {
  LabeledPart._(this._element, this._owner, this._node);

  final Element _element;
  final RenderBox _owner;
  final SemanticsNode _node;

  /// Its middle, in the view's coordinates.
  Offset get center {
    final Matrix4? transform = _node.transform;
    final Offset middle = _node.rect.center;
    return _owner.localToGlobal(
      transform == null ? middle : MatrixUtils.transformPoint(transform, middle),
    );
  }

  /// Whether a finger on [center] would reach the widget.
  bool get isHitTestable {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, center, View.of(_element).viewId);
    return result.path.any((HitTestEntry entry) => entry.target == _owner);
  }

  /// Runs its own tap action. False if it has none.
  bool performTap() {
    if (!_node.getSemanticsData().hasAction(SemanticsAction.tap)) {
      return false;
    }
    _node.owner!.performAction(_node.id, SemanticsAction.tap);
    return true;
  }
}

void _describe(SemanticsNode node, int depth, List<String> lines) {
  if (node.isInvisible) {
    return;
  }
  final SemanticsData data = node.getSemanticsData();
  // Scrolled out of view.
  if (data.flagsCollection.isHidden) {
    return;
  }
  final String? line = _line(data);
  if (line != null) {
    lines.add('${'  ' * depth}$line');
  }
  if (!node.mergeAllDescendantsIntoThisNode) {
    for (final SemanticsNode child in node.debugListChildrenInOrder(
      DebugSemanticsDumpOrder.traversalOrder,
    )) {
      _describe(child, line == null ? depth : depth + 1, lines);
    }
  }
}

String? _line(SemanticsData data) {
  final SemanticsFlags flags = data.flagsCollection;
  final bool canTap = data.hasAction(SemanticsAction.tap);
  final String? kind = switch (flags) {
    SemanticsFlags(isTextField: true) => 'text field',
    SemanticsFlags(isSlider: true) => 'slider',
    SemanticsFlags(isToggled: != Tristate.none) => 'switch',
    SemanticsFlags(isChecked: != CheckedState.none, isInMutuallyExclusiveGroup: true) => 'radio',
    SemanticsFlags(isChecked: != CheckedState.none) => 'checkbox',
    SemanticsFlags(isLink: true) => 'link',
    SemanticsFlags(isButton: true) => 'button',
    SemanticsFlags(isHeader: true) => 'header',
    SemanticsFlags(isImage: true) => 'image',
    _ when canTap => 'tappable',
    _ => null,
  };
  final scrolls = <String>[
    if (data.hasAction(SemanticsAction.scrollUp)) 'down',
    if (data.hasAction(SemanticsAction.scrollDown)) 'up',
    if (data.hasAction(SemanticsAction.scrollLeft)) 'right',
    if (data.hasAction(SemanticsAction.scrollRight)) 'left',
  ];
  final parts = <String>[
    ?kind,
    if (data.label.isNotEmpty) jsonEncode(data.label),
    if (data.value.isNotEmpty) '= ${jsonEncode(data.value)}',
    if (data.hint.isNotEmpty) 'hint ${jsonEncode(data.hint)}',
    if (data.tooltip.isNotEmpty && data.tooltip != data.label)
      'tooltip ${jsonEncode(data.tooltip)}',
    if (data.identifier.isNotEmpty) 'id ${jsonEncode(data.identifier)}',
    if (flags.isChecked == CheckedState.isTrue || flags.isToggled == Tristate.isTrue) 'on',
    if (flags.isChecked == CheckedState.isFalse || flags.isToggled == Tristate.isFalse) 'off',
    if (flags.isChecked == CheckedState.mixed) 'mixed',
    if (flags.isSelected == Tristate.isTrue) 'selected',
    if (flags.isExpanded == Tristate.isTrue) 'expanded',
    if (flags.isExpanded == Tristate.isFalse) 'collapsed',
    if (flags.isFocused == Tristate.isTrue) 'focused',
    if (flags.isEnabled == Tristate.isFalse) 'disabled',
    if (scrolls.isNotEmpty) 'scrolls ${scrolls.join(' and ')}',
  ];
  return parts.isEmpty ? null : parts.join(' ');
}
