import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'liquid_glass_physics.dart';
import 'liquid_glass_surface.dart';

/// Apple iOS 27 Clear Liquid Glass Slider matching `slider.css` / `slider.js`:
/// - Host height `45px`, track height `14px` (`r = 7`), off `rgba(137,137,143,0.35)`
/// - `41 x 27` wrapper with `THUMB_FORWARD_OFFSET = 4`, `68 x 45` inner lens (`LENS_R = 22.5`)
/// - Rest: `scale: 0.60`, `fill: 1.0`; Interactive: `scale: 1.0`, `fill: 0.02`
/// - Springs: `xSpring(580, 42)`, `pressSpring(2000, 80)`, `stretchSpring(400, 36)`
class LiquidGlassSlider extends StatefulWidget {
  const LiquidGlassSlider({
    super.key,
    required this.value,
    required this.onChanged,
    this.activeColor = const Color(0xFF007AFF),
  });

  final double value;
  final ValueChanged<double> onChanged;
  final Color activeColor;

  @override
  State<LiquidGlassSlider> createState() => _LiquidGlassSliderState();
}

class _LiquidGlassSliderState extends State<LiquidGlassSlider>
    with SingleTickerProviderStateMixin {
  static const double _hostHeight = 45.0;
  static const double _trackHeight = 14.0;
  static const double _restThumbW = 41.0;
  static const double _restThumbH = 27.0;
  static const double _lensW = 68.0;
  static const double _lensH = 45.0;
  static const double _lensRadius = 22.5;
  static const double _thumbForwardOffset = 4.0;
  static const double _restScale = 0.60;
  static const double _pressScale = 1.0;
  static const double _restFill = 1.0;
  static const double _pressFill = 0.02;
  static const double _stretchSpeed = 2400.0;
  static const double _stretchMax = 0.18;

  late final Ticker _ticker;
  late final EulerSpring _xSpring;
  late final EulerSpring _pressSpring;
  late final EulerSpring _stretchSpring;
  Duration _lastTick = Duration.zero;

  bool _hasLayout = false;
  bool _dragging = false;
  bool _pressed = false;
  bool _pointerDownMoved = false;
  double _pointerDownX = 0.0;
  double _trackWidth = 200.0;
  double _targetX = 0.0;
  double _targetValue = 0.64;

  double get _usableWidth =>
      (_trackWidth - _restThumbW + _thumbForwardOffset * 2).clamp(1.0, double.infinity);

  double _valToX(double v) => v.clamp(0.0, 1.0) * _usableWidth;
  double _xToVal(double x) => (x / _usableWidth).clamp(0.0, 1.0);

  double _pointerToVal(double dx) {
    final x = dx - (_restThumbW / 2) + (_thumbForwardOffset / 2);
    return _xToVal(x);
  }

  @override
  void initState() {
    super.initState();
    _targetValue = widget.value.clamp(0.0, 1.0);
    _xSpring = EulerSpring(value: 0.0, stiffness: 580.0, damping: 42.0);
    _pressSpring = EulerSpring(value: 0.0, stiffness: 2000.0, damping: 80.0);
    _stretchSpring = EulerSpring(value: 0.0, stiffness: 400.0, damping: 36.0);
    _ticker = createTicker(_onTick);
  }

  @override
  void didUpdateWidget(LiquidGlassSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dragging && (widget.value - oldWidget.value).abs() > 0.001) {
      _targetValue = widget.value.clamp(0.0, 1.0);
      if (_hasLayout) {
        _targetX = _valToX(_targetValue);
      }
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

    final settledX = _dragging ? true : _xSpring.step(_targetX, dt);
    final dist = (_targetX - _xSpring.value).abs();
    final speed = _xSpring.velocity.abs();

    final stretchTarget = (speed / _stretchSpeed).clamp(0.0, _stretchMax);
    final settledStretch = _stretchSpring.step(stretchTarget, dt);

    final pressTarget = (_pressed || _dragging || dist > 0.5 || speed > 18.0)
        ? 1.0
        : 0.0;
    final settledPress = _pressSpring.step(pressTarget, dt);

    if (mounted) setState(() {});

    if (!_pressed && !_dragging && settledX && settledStretch && settledPress) {
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (!_hasLayout || (_trackWidth - width).abs() > 0.5) {
          _trackWidth = width;
          _targetX = _valToX(_targetValue);
          if (!_hasLayout) {
            _hasLayout = true;
            _xSpring.snap(_targetX);
          } else if (!_dragging) {
            _xSpring.snap(_targetX);
          }
        }

        final val = _xToVal(_xSpring.value);
        final press = _pressSpring.value.clamp(0.0, 1.0);
        final stretch = _stretchSpring.value.clamp(0.0, _stretchMax);

        // Wrapper left: -2 at 0% .. (width - 39) at 100% -> 40.8px scaled lens overhangs 1.9px symmetrically
        final wrapperLeft = (-_thumbForwardOffset / 2) + val * _usableWidth;

        // Fill emergence & completion blend (zero bleed at 0%, full flush cap at 100%)
        final double fillWidth;
        if (val <= 0.002) {
          fillWidth = 0.0;
        } else {
          final emerge = (val / 0.04).clamp(0.0, 1.0);
          final capBlend = ((val - 0.90) / 0.10).clamp(0.0, 1.0);
          final centerReach = (wrapperLeft + _restThumbW * 0.5 + 10.0) * emerge;
          fillWidth = (centerReach + (width - centerReach) * capBlend)
              .clamp(0.0, width);
        }

        final lensScale = _restScale + (_pressScale - _restScale) * press;
        final scaleX = lensScale * (1.0 + stretch);
        final scaleY = lensScale / (1.0 + stretch * 0.45);
        final fillAlpha = _restFill + (_pressFill - _restFill) * press;

        return Listener(
          onPointerDown: (e) {
            _pressed = true;
            _pointerDownMoved = false;
            _pointerDownX = e.localPosition.dx;
            final tapped = _pointerToVal(e.localPosition.dx);
            _dragging = (tapped - val).abs() < 0.08;
            _targetValue = tapped;
            _targetX = _valToX(tapped);
            if (_dragging) {
              _xSpring.snap(_targetX);
            }
            HapticFeedback.selectionClick();
            widget.onChanged(tapped);
            _ensureTicking();
          },
          onPointerMove: (e) {
            if ((e.localPosition.dx - _pointerDownX).abs() > 2.5) {
              _pointerDownMoved = true;
              _dragging = true;
            }
            if (!_dragging || !_pointerDownMoved) return;
            final next = _pointerToVal(e.localPosition.dx);
            final nextX = _valToX(next);
            final approxVel = (nextX - _xSpring.value) * 60.0;
            _xSpring.velocity = approxVel;
            _targetValue = next;
            _targetX = nextX;
            _xSpring.value = nextX;
            widget.onChanged(next);
            _ensureTicking();
          },
          onPointerUp: (_) {
            _pressed = false;
            _dragging = false;
            _ensureTicking();
          },
          onPointerCancel: (_) {
            _pressed = false;
            _dragging = false;
            _ensureTicking();
          },
          child: SizedBox(
            height: _hostHeight,
            width: double.infinity,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.centerLeft,
              children: [
                Container(
                  height: _trackHeight,
                  decoration: BoxDecoration(
                    color: const Color(0x5989898F), // rgba(137, 137, 143, 0.35)
                    borderRadius: BorderRadius.circular(_trackHeight / 2),
                  ),
                ),
                if (fillWidth > 0.5)
                  Container(
                    width: fillWidth,
                    height: _trackHeight,
                    decoration: BoxDecoration(
                      color: widget.activeColor,
                      borderRadius: BorderRadius.circular(_trackHeight / 2),
                    ),
                  ),
                Positioned(
                  left: wrapperLeft,
                  width: _restThumbW,
                  height: _restThumbH,
                  child: Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      Positioned(
                        left: (_restThumbW - _lensW) / 2,
                        top: (_restThumbH - _lensH) / 2,
                        width: _lensW,
                        height: _lensH,
                        child: Transform.scale(
                          scaleX: scaleX,
                          scaleY: scaleY,
                          child: press < 0.06
                              ? Container(
                                  width: _lensW,
                                  height: _lensH,
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(_lensRadius),
                                    boxShadow: const <BoxShadow>[
                                      BoxShadow(
                                        color: Color(0x28000000),
                                        blurRadius: 10,
                                        offset: Offset(0, 3),
                                      ),
                                    ],
                                  ),
                                )
                              : LiquidGlassSurface(
                                  width: _lensW,
                                  height: _lensH,
                                  borderRadius: _lensRadius,
                                  glassStrength: 0.14,
                                  interactive: press,
                                  refraction: 14.0,
                                  fillOpacity: fillAlpha,
                                  accentWetColor: widget.activeColor,
                                  child: const SizedBox.expand(),
                                ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// iOS grouped segmented control matching `glass-segmented.js`:
/// staggered `leftSpring(260, 16)` + `rightSpring(260, 16)` with `90ms`
/// trailing-edge delay and liquid puff `1 + energy * 0.14`.
class LiquidGlassSegmentedControl extends StatefulWidget {
  const LiquidGlassSegmentedControl({
    super.key,
    required this.segments,
    required this.selectedIndex,
    required this.onChanged,
  });

  final List<String> segments;
  final int selectedIndex;
  final ValueChanged<int> onChanged;

  @override
  State<LiquidGlassSegmentedControl> createState() =>
      _LiquidGlassSegmentedControlState();
}

class _LiquidGlassSegmentedControlState
    extends State<LiquidGlassSegmentedControl> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  late final EulerSpring _leftSpring;
  late final EulerSpring _rightSpring;
  Duration _lastTick = Duration.zero;
  Timer? _trailTimer;

  double _leftTarget = 0.0;
  double _rightTarget = 1.0;

  @override
  void initState() {
    super.initState();
    _leftTarget = widget.selectedIndex.toDouble();
    _rightTarget = (widget.selectedIndex + 1).toDouble();
    _leftSpring = EulerSpring(value: _leftTarget, stiffness: 260.0, damping: 16.0);
    _rightSpring = EulerSpring(value: _rightTarget, stiffness: 260.0, damping: 16.0);
    _ticker = createTicker(_onTick);
  }

  @override
  void didUpdateWidget(LiquidGlassSegmentedControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedIndex != oldWidget.selectedIndex) {
      _retarget(oldWidget.selectedIndex, widget.selectedIndex);
    }
  }

  void _retarget(int from, int to) {
    _trailTimer?.cancel();
    if (to > from) {
      _rightTarget = (to + 1).toDouble();
      _trailTimer = Timer(const Duration(milliseconds: 90), () {
        if (!mounted) return;
        _leftTarget = to.toDouble();
        _ensureTicking();
      });
    } else {
      _leftTarget = to.toDouble();
      _trailTimer = Timer(const Duration(milliseconds: 90), () {
        if (!mounted) return;
        _rightTarget = (to + 1).toDouble();
        _ensureTicking();
      });
    }
    _ensureTicking();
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

    final settledL = _leftSpring.step(_leftTarget, dt);
    final settledR = _rightSpring.step(_rightTarget, dt);

    if (mounted) setState(() {});

    if (settledL && settledR && !(_trailTimer?.isActive ?? false)) {
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _trailTimer?.cancel();
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 32,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: const Color(0x1F767680),
        borderRadius: BorderRadius.circular(16),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final segWidth = constraints.maxWidth / widget.segments.length;
          final leftEdge = _leftSpring.value.clamp(0.0, widget.segments.length.toDouble());
          final rightEdge = _rightSpring.value.clamp(0.0, widget.segments.length.toDouble());
          final span = (rightEdge - leftEdge).clamp(1.0, widget.segments.length.toDouble());
          final pillLeft = leftEdge * segWidth;
          final pillWidth = (span * segWidth).clamp(segWidth, constraints.maxWidth);
          final energy = (span - 1.0).clamp(0.0, 1.0);
          final puffY = 1.0 + energy * 0.14;

          return Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: pillLeft,
                top: 0,
                bottom: 0,
                width: pillWidth,
                child: Transform.scale(
                  scaleY: puffY,
                  child: Container(
                    decoration: BoxDecoration(
                      color: Color.lerp(
                        Colors.white,
                        Colors.white.withValues(alpha: 0.75),
                        energy,
                      ),
                      borderRadius: BorderRadius.circular(14),
                      boxShadow: const <BoxShadow>[
                        BoxShadow(
                          color: Color(0x1F000000),
                          blurRadius: 8,
                          offset: Offset(0, 3),
                        ),
                        BoxShadow(
                          color: Color(0x0A000000),
                          blurRadius: 1,
                          offset: Offset(0, 1),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Row(
                children: [
                  for (var i = 0; i < widget.segments.length; i++)
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          widget.onChanged(i);
                        },
                        child: Center(
                          child: Text(
                            widget.segments[i],
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: i == widget.selectedIndex
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: Colors.black,
                              letterSpacing: -0.1,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}
