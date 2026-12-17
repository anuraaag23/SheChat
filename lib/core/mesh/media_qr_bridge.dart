import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class PickedMediaPayload {
  const PickedMediaPayload({
    required this.fileName,
    required this.mimeType,
    required this.bytes,
    this.path,
  });

  final String fileName;
  final String mimeType;
  final Uint8List bytes;
  final String? path;

  static PickedMediaPayload? fromMap(Map<dynamic, dynamic>? raw) {
    if (raw == null) return null;
    final name = raw['fileName'] as String?;
    final mime = raw['mimeType'] as String?;
    final data = raw['bytes'];
    if (name == null || mime == null || data is! Uint8List) return null;
    return PickedMediaPayload(
      fileName: name,
      mimeType: mime,
      bytes: data,
      path: raw['path'] as String?,
    );
  }
}

/// Platform channel for lightweight zero-bloat native media, voice, document opening,
/// and offline ZXing QR scan.
class MediaQrBridge {
  MediaQrBridge({
    MethodChannel? channel,
    this.enablePlatformChannel = true,
  }) : _channel = channel ?? const MethodChannel('com.shechat.app/media_qr') {
    if (_canUseNativeChannel) {
      _channel.setMethodCallHandler(_handlePlatformCall);
    }
  }

  final MethodChannel _channel;
  final bool enablePlatformChannel;
  VoidCallback? onAudioCompleted;
  ValueChanged<String>? onNotificationOpened;

  bool get _canUseNativeChannel => !kIsWeb && enablePlatformChannel;

  Future<dynamic> _handlePlatformCall(MethodCall call) async {
    if (call.method == 'onAudioCompleted') {
      onAudioCompleted?.call();
    } else if (call.method == 'onNotificationOpened') {
      final roomId = call.arguments as String?;
      if (roomId != null && roomId.isNotEmpty) {
        onNotificationOpened?.call(roomId);
      }
    }
    return null;
  }

  Future<String?> getMediaDir() async {
    if (!_canUseNativeChannel) return null;
    try {
      return await _channel.invokeMethod<String>('getMediaDir');
    } catch (_) {
      return null;
    }
  }

  Future<String?> scanQrCode() async {
    if (!_canUseNativeChannel) return null;
    try {
      return await _channel.invokeMethod<String>('scanQr');
    } catch (_) {
      return null;
    }
  }

  Future<PickedMediaPayload?> pickImage() async {
    if (!_canUseNativeChannel) return null;
    try {
      final raw = await _channel.invokeMapMethod<dynamic, dynamic>('pickImage');
      return PickedMediaPayload.fromMap(raw);
    } catch (_) {
      return null;
    }
  }

  Future<PickedMediaPayload?> pickFile() async {
    if (!_canUseNativeChannel) return null;
    try {
      final raw = await _channel.invokeMapMethod<dynamic, dynamic>('pickFile');
      return PickedMediaPayload.fromMap(raw);
    } on PlatformException {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  Future<bool> startVoiceRecording() async {
    if (!_canUseNativeChannel) return false;
    try {
      return await _channel.invokeMethod<bool>('startVoiceRecord') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<PickedMediaPayload?> stopVoiceRecording() async {
    if (!_canUseNativeChannel) return null;
    try {
      final raw = await _channel.invokeMapMethod<dynamic, dynamic>(
        'stopVoiceRecord',
      );
      return PickedMediaPayload.fromMap(raw);
    } catch (_) {
      return null;
    }
  }

  Future<bool> playAudio(String path) async {
    if (!_canUseNativeChannel) return false;
    try {
      return await _channel.invokeMethod<bool>('playAudio', <String, dynamic>{
            'path': path,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopAudio() async {
    if (!_canUseNativeChannel) return;
    try {
      await _channel.invokeMethod<void>('stopAudio');
    } catch (_) {}
  }

  Future<String> openFile({
    required String path,
    String? mimeType,
    String? fileName,
    bool allowExecutable = false,
  }) async {
    if (!_canUseNativeChannel) return 'UNSUPPORTED';
    try {
      return await _channel.invokeMethod<String>('openFile', <String, dynamic>{
            'path': path,
            'mimeType': mimeType,
            'fileName': fileName,
            'allowExecutable': allowExecutable,
          }) ??
          'ERROR';
    } catch (_) {
      return 'ERROR';
    }
  }

  Future<String?> saveToDownloads({
    required String path,
    String? mimeType,
    String? fileName,
  }) async {
    if (!_canUseNativeChannel) return null;
    try {
      return await _channel.invokeMethod<String>(
        'saveToDownloads',
        <String, dynamic>{
          'path': path,
          'mimeType': mimeType,
          'fileName': fileName,
        },
      );
    } catch (_) {
      return null;
    }
  }

  Future<bool> showMessageNotification({
    required String title,
    required String body,
    required String roomId,
  }) async {
    if (!_canUseNativeChannel) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'showMessageNotification',
            <String, dynamic>{
              'title': title,
              'body': body,
              'roomId': roomId,
            },
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<String?> getInitialNotificationRoom() async {
    if (!_canUseNativeChannel) return null;
    try {
      return await _channel.invokeMethod<String>('getInitialNotificationRoom');
    } catch (_) {
      return null;
    }
  }
}
