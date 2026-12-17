import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'liquid_glass_physics.dart';
import 'liquid_glass_surface.dart';

/// Apple iOS 27 Clear Liquid Glass Toggle Switch matching `toggle.css` / `toggle.js`:
/// - Track: `72 x 30`, radius `15`, off `rgba(148,148,159,0.47)`, on `#34C759`
/// - Thumb: `65 x 41`, radius `20.5`, `left: -9.7`, `TRAVEL = 26.4`
/// - Rest: `scale: 0.65`, `whiteOp: 1.0`; Press/Transit: `scale: 0.90`, `whiteOp: 0.10`
/// - Springs: `posSpring(1800, 85)`, `pressSpring(3000, 105)`, `tintSpring(1800, 85)`
class LiquidGlassToggle extends StatefulWidget {
  const LiquidGlassToggle({
    super.key,
    required this.value,
    required this.onChanged,
    this.activeColor = const Color(0xFF34C759),
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final Color activeColor;
  final String? semanticLabel;

  @override
  State<LiquidGlassToggle> createState() => _LiquidGlassToggleState();
}

class _LiquidGlassToggleState extends State<LiquidGlassToggle>
    with SingleTickerProviderStateMixin {
  static const double _trackWidth = 72.0;
  static const double _trackHeight = 30.0;
  static const double _thumbWidth = 65.0;
  static const double _thumbHeight = 41.0;
  static const double _baseLeft = -9.7;
  static const double _baseTop = (_trackHeight - _thumbHeight) / 2.0; // -5.5
  static const double _travel = 26.4;
  static const double _restScale = 0.65;
  static const double _pressScale = 0.90;
  static const double _restWhiteOp = 1.0;
  static const double _pressWhiteOp = 0.10;

  late final Ticker _ticker;
  late final EulerSpring _posSpring;
  late final EulerSpring _pressSpring;
  late final EulerSpring _tintSpring;
  Duration _lastTick = Duration.zero;

  bool _pressed = false;
  bool _dragMoved = false;
  double _targetPos = 0.0;
  double _targetTint = 0.0;
  double _dragStartValue = 0.0;
  double _dragAccumDx = 0.0;

  @override
  void initState() {
    super.initState();
    final initial = widget.value ? 1.0 : 0.0;
    _targetPos = initial;
    _targetTint = initial;
    _posSpring = EulerSpring(
      value: initial,
      stiffness: 1800.0,
      damping: 85.0,
    );
    _pressSpring = EulerSpring(
      value: 0.0,
      stiffness: 3000.0,
      damping: 105.0,
    );
    _tintSpring = EulerSpring(
      value: initial,
      stiffness: 1800.0,
      damping: 85.0,
    );
    _ticker = createTicker(_onTick);
  }

  @override
  void didUpdateWidget(LiquidGlassToggle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != oldWidget.value && !_pressed) {
      final v = widget.value ? 1.0 : 0.0;
      _targetPos = v;
      _targetTint = v;
      _ensureTicking();
    }
  }

  void _ensureTicking() {
    if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final dt = _lastTick == Duration.zero
        ? 1.0 / 120.0
        : (elapsed - _lastTick).inMicroseconds / 1000000.0;
    _lastTick = elapsed;

    final settledPos = (_pressed && _dragMoved)
        ? true
        : _posSpring.step(_targetPos, dt);
    final settledTint = (_pressed && _dragMoved)
        ? true
        : _tintSpring.step(_targetTint, dt);

    // Relax back to ceramic white once distance <= 0.15 or settled (per toggle.js)
    final dist = (_targetPos - _posSpring.value).abs();
    final pressTarget = (_pressed || dist > 0.15) ? 1.0 : 0.0;
    final settledPress = _pressSpring.step(pressTarget, dt);

    if (mounted) setState(() {});

    if (!_pressed && settledPos && settledTint && settledPress) {
      _ticker.stop();
    }
  }

  void _handlePointerDown(PointerDownEvent e) {
    _pressed = true;
    _dragMoved = false;
    _dragStartValue = _posSpring.value;
    _dragAccumDx = 0.0;
    _ensureTicking();
  }

  void _handleHorizontalDragUpdate(DragUpdateDetails details) {
    _dragAccumDx += details.delta.dx;
    if (_dragAccumDx.abs() > 2.5) {
      _dragMoved = true;
    }
    if (_dragMoved) {
      final next = (_dragStartValue + (_dragAccumDx / _travel)).clamp(0.0, 1.0);
      _posSpring.value = next;
      _tintSpring.value = next;
      _targetPos = next;
      _targetTint = next;
      if (mounted) setState(() {});
    }
  }

  void _finishInteraction() {
    if (!_pressed) return;
    _pressed = false;
    final bool nextValue;
    if (_dragMoved) {
      nextValue = _posSpring.value >= 0.5;
    } else {
      nextValue = !widget.value;
    }
    final target = nextValue ? 1.0 : 0.0;
    _targetPos = target;
    _targetTint = target;
    if (nextValue != widget.value) {
      HapticFeedback.selectionClick();
      widget.onChanged(nextValue);
    }
    _ensureTicking();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pos = _posSpring.value.clamp(0.0, 1.0);
    final tint = _tintSpring.value.clamp(0.0, 1.0);
    final press = _pressSpring.value.clamp(0.0, 1.0);

    final trackColor = Color.lerp(
      const Color(0x7894949F), // rgba(148, 148, 159, 0.47)
      widget.activeColor,
      tint,
    )!;

    final scale = _restScale + (_pressScale - _restScale) * press;
    final velocityStretch = (_posSpring.velocity.abs() * 0.008).clamp(0.0, 0.08);
    final whiteOpacity = _restWhiteOp + (_pressWhiteOp - _restWhiteOp) * press;
    final left = _baseLeft + pos * _travel;

    return Semantics(
      toggled: widget.value,
      label: widget.semanticLabel,
      child: Listener(
        onPointerDown: _handlePointerDown,
        onPointerUp: (_) => _finishInteraction(),
        onPointerCancel: (_) => _finishInteraction(),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: _handleHorizontalDragUpdate,
          onHorizontalDragEnd: (_) => _finishInteraction(),
          child: SizedBox(
            width: _trackWidth,
            height: _trackHeight,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.centerLeft,
              children: [
                Container(
                  width: _trackWidth,
                  height: _trackHeight,
                  decoration: BoxDecoration(
                    color: trackColor,
                    borderRadius: BorderRadius.circular(_trackHeight / 2),
                  ),
                ),
                Positioned(
                  left: left,
                  top: _baseTop,
                  child: Transform.scale(
                    scaleX: scale * (1.0 + velocityStretch),
                    scaleY: scale / (1.0 + velocityStretch * 0.4),
                    child: _CeramicGlassThumb(
                      width: _thumbWidth,
                      height: _thumbHeight,
                      radius: _thumbHeight / 2,
                      whiteOpacity: whiteOpacity,
                      press: press,
                      wetColor: Color.lerp(Colors.white, widget.activeColor, tint),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CeramicGlassThumb extends StatelessWidget {
  const _CeramicGlassThumb({
    required this.width,
    required this.height,
    required this.radius,
    required this.whiteOpacity,
    required this.press,
    this.wetColor,
  });

  final double width;
  final double height;
  final double radius;
  final double whiteOpacity;
  final double press;
  final Color? wetColor;

  @override
  Widget build(BuildContext context) {
    if (press < 0.06) {
      return Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[Colors.white, Color(0xFFF4F4F6)],
          ),
          boxShadow: const <BoxShadow>[
            BoxShadow(
              color: Color(0x33000000),
              blurRadius: 8,
              offset: Offset(0, 3),
            ),
            BoxShadow(
              color: Color(0x26000000),
              blurRadius: 1,
            ),
          ],
        ),
      );
    }

    return LiquidGlassSurface(
      width: width,
      height: height,
      borderRadius: radius,
      glassStrength: 0.14,
      interactive: press,
      refraction: 14.0,
      fillOpacity: whiteOpacity,
      accentWetColor: wetColor,
      child: const SizedBox.expand(),
    );
  }
}
