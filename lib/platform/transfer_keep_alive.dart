import 'dart:io';

import 'package:flutter/services.dart';

/// Keeps the Android process running while something is being shared,
/// received or packaged. Does nothing on other platforms.
class TransferKeepAlive {
  const TransferKeepAlive._();

  static const MethodChannel _channel = MethodChannel('sharecare/keep_alive');
  static final Set<String> _holders = <String>{};

  static Future<void> hold(String tag) async {
    if (!Platform.isAndroid) return;
    final bool first = _holders.isEmpty;
    _holders.add(tag);
    if (first) await _invoke('start');
  }

  static Future<void> release(String tag) async {
    if (!Platform.isAndroid) return;
    if (_holders.remove(tag) && _holders.isEmpty) await _invoke('stop');
  }

  static Future<void> _invoke(String method) async {
    try {
      await _channel.invokeMethod<void>(method);
    } catch (_) {
      // The transfer still works in the foreground if the service fails.
    }
  }
}