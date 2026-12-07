import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Page buttons some e-readers report as volume up/down.
///
/// Android's volume keys do not reliably reach Flutter, so `MainActivity`
/// intercepts them while an article asks for it and calls back here.
class PageKeys {
  PageKeys._() {
    _channel.setMethodCallHandler(_onCall);
  }

  static final instance = PageKeys._();

  static const _channel = MethodChannel('einkreader/keys');

  final _handlers = <void Function(bool next)>[];
  bool _active = false;
  bool _enabled = false;

  /// The reader is in paged mode with the setting on.
  void setActive(bool active) {
    _active = active;
    unawaited(_sync());
  }

  /// An article screen wants page events; the most recent one handles them.
  void attach(void Function(bool next) handler) {
    _handlers.add(handler);
    unawaited(_sync());
  }

  void detach(void Function(bool next) handler) {
    _handlers.remove(handler);
    unawaited(_sync());
  }

  Future<void> _sync() async {
    final enabled = _active && _handlers.isNotEmpty;
    if (enabled == _enabled) return;
    _enabled = enabled;
    try {
      await _channel.invokeMethod<void>('setEnabled', enabled);
    } on MissingPluginException {
      // Desktop and widget tests have no native side.
    }
  }

  Future<void> _onCall(MethodCall call) async {
    if (call.method == 'page' && _active && _handlers.isNotEmpty) {
      _handlers.last(call.arguments == 'next');
    }
  }

  @visibleForTesting
  void debugReset() {
    _handlers.clear();
    _active = false;
    _enabled = false;
  }
}
