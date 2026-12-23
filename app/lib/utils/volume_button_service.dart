import 'package:flutter/services.dart';

class VolumeButtonService {
  static final VolumeButtonService _instance = VolumeButtonService._internal();
  static const MethodChannel _channel = MethodChannel('volume_channel');

  factory VolumeButtonService() {
    return _instance;
  }

  VolumeButtonService._internal() {
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  final Map<String, void Function(int)> _listeners = {};

  void registerListener(String key, void Function(int) listener) {
    _listeners[key] = listener;
  }

  void unregisterListener(String key) {
    _listeners.remove(key);
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    if (call.method == 'volume_button_pressed') {
      final event = call.arguments as int;
      // A copy: a press can open or close a screen, which adds or removes one.
      for (final listener in _listeners.values.toList()) {
        listener(event);
      }
    }
  }
}
