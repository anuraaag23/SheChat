import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

class DisplayPerfSnapshot {
  const DisplayPerfSnapshot({
    required this.activeHz,
    required this.maxSupportedHz,
    required this.supportedHz,
    required this.targetCeilingHz,
    required this.avgFrameMs,
    required this.worstFrameMs,
    required this.measuredFrames,
  });

  static const DisplayPerfSnapshot initial = DisplayPerfSnapshot(
    activeHz: 60.0,
    maxSupportedHz: 60.0,
    supportedHz: <double>[60.0],
    targetCeilingHz: 240.0,
    avgFrameMs: 0.0,
    worstFrameMs: 0.0,
    measuredFrames: 0,
  );

  final double activeHz;
  final double maxSupportedHz;
  final List<double> supportedHz;
  final double targetCeilingHz;
  final double avgFrameMs;
  final double worstFrameMs;
  final int measuredFrames;

  double get effectiveHz =>
      maxSupportedHz > activeHz ? maxSupportedHz : activeHz;

  double get frameBudgetMs => effectiveHz > 0 ? 1000.0 / effectiveHz : 16.67;

  DisplayPerfSnapshot copyWith({
    double? activeHz,
    double? maxSupportedHz,
    List<double>? supportedHz,
    double? targetCeilingHz,
    double? avgFrameMs,
    double? worstFrameMs,
    int? measuredFrames,
  }) {
    return DisplayPerfSnapshot(
      activeHz: activeHz ?? this.activeHz,
      maxSupportedHz: maxSupportedHz ?? this.maxSupportedHz,
      supportedHz: supportedHz ?? this.supportedHz,
      targetCeilingHz: targetCeilingHz ?? this.targetCeilingHz,
      avgFrameMs: avgFrameMs ?? this.avgFrameMs,
      worstFrameMs: worstFrameMs ?? this.worstFrameMs,
      measuredFrames: measuredFrames ?? this.measuredFrames,
    );
  }
}

/// Queries native display capabilities (supporting up to 240 Hz / 165+ fps)
/// and records real Flutter `FrameTiming` build + raster durations without
/// adding allocation overhead to frame callbacks.
class DisplayPerfMonitor {
  DisplayPerfMonitor({
    MethodChannel? channel,
    this.enablePlatformChannel = true,
  }) : _channel = channel ?? const MethodChannel('com.shechat.app/display_perf');

  final MethodChannel _channel;
  final bool enablePlatformChannel;
  final ValueNotifier<DisplayPerfSnapshot> notifier =
      ValueNotifier<DisplayPerfSnapshot>(DisplayPerfSnapshot.initial);

  bool _attached = false;
  bool _disposed = false;
  DateTime _lastPublish = DateTime.fromMillisecondsSinceEpoch(0);
  double _emaFrameMs = 0.0;
  double _worstFrameMs = 0.0;
  int _frames = 0;

  Future<void> initialize() async {
    if (!_attached && !_disposed && enablePlatformChannel) {
      try {
        SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
        _attached = true;
      } catch (_) {
        _attached = false;
      }
    }
    if (enablePlatformChannel) {
      unawaited(refreshDisplayInfo(requestPeak: true));
    }
  }

  Future<void> refreshDisplayInfo({bool requestPeak = false}) async {
    if (_disposed || !enablePlatformChannel) return;
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>(
        requestPeak ? 'requestPeakRefreshRate' : 'getDisplayPerfInfo',
      );
      if (map == null || _disposed) return;
      final active = (map['activeHz'] as num?)?.toDouble() ?? 60.0;
      final maxHz = (map['maxSupportedHz'] as num?)?.toDouble() ?? active;
      final ceiling = (map['targetCeilingHz'] as num?)?.toDouble() ?? 240.0;
      final rawSupported = map['supportedHz'];
      final supported = rawSupported is List
          ? rawSupported.whereType<num>().map((e) => e.toDouble()).toList()
          : <double>[active];
      notifier.value = notifier.value.copyWith(
        activeHz: active,
        maxSupportedHz: maxHz,
        supportedHz: supported,
        targetCeilingHz: ceiling,
      );
    } on MissingPluginException {
      // Unsupported on host unit-test runner; retain safe default.
    } catch (_) {
      // Ignore platform channel query failures gracefully.
    }
  }

  void _onFrameTimings(List<FrameTiming> timings) {
    if (_disposed || timings.isEmpty) return;
    for (final timing in timings) {
      final totalMs = timing.totalSpan.inMicroseconds / 1000.0;
      _frames++;
      _emaFrameMs = _frames == 1 ? totalMs : (_emaFrameMs * 0.85) + (totalMs * 0.15);
      if (totalMs > _worstFrameMs) {
        _worstFrameMs = totalMs;
      }
    }

    final now = DateTime.now();
    if (now.difference(_lastPublish) >= const Duration(milliseconds: 750)) {
      _lastPublish = now;
      notifier.value = notifier.value.copyWith(
        avgFrameMs: _emaFrameMs,
        worstFrameMs: _worstFrameMs,
        measuredFrames: _frames,
      );
    }
  }

  void dispose() {
    _disposed = true;
    if (_attached) {
      SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
      _attached = false;
    }
    notifier.dispose();
  }
}
