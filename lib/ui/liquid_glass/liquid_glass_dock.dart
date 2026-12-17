import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'liquid_glass_physics.dart';
import 'liquid_glass_surface.dart';

class LiquidGlassDockTab {
  const LiquidGlassDockTab({
    required this.label,
    required this.icon,
    this.badgeCount = 0,
  });

  final String label;
  final IconData icon;
  final int badgeCount;
}

/// Authentic iOS 27 Clear Liquid Glass Floating Dock (`58px` height, `29px`
/// capsule radius, `46px` optical pill) matching `dock.css` / `dock.js` /
/// `glass-tabbar.js`: `xSpring(520,40)`, `stretchSpring(520,44)` (`2600 / 0.20`),
/// `pressSpring(900,46)` swelling `1.12x` with `0.08` thin refractive glass,
/// `--lg-tab-sink: 0.90`, and icon bounce spring `(340, 15)`.
class LiquidGlassDock extends StatefulWidget {
  const LiquidGlassDock({
    super.key,
    required this.tabs,
    required this.selectedIndex,
    required this.onChanged,
    this.glassStrength = 0.64,
    this.minimized = 0.0,
  });

  final List<LiquidGlassDockTab> tabs;
  final int selectedIndex;
  final ValueChanged<int> onChanged;
  final double glassStrength;
  final double minimized;

  @override
  State<LiquidGlassDock> createState() => _LiquidGlassDockState();
}

class _LiquidGlassDockState extends State<LiquidGlassDock>
    with SingleTickerProviderStateMixin {
  static const double _dockRestHeight = 58.0;
  static const double _dockMinHeight = 48.0;
  static const double _dockPad = 6.0;
  static const double _stretchMax = 0.20;
  static const double _stretchSpeed = 2600.0;
  static const double _pressSwell = 0.12;
  static const double _tabSinkScale = 0.90;

  late final Ticker _ticker;
  late final EulerSpring _xSpring;
  late final EulerSpring _stretchSpring;
  late final EulerSpring _pressSpring;
  late final EulerSpring _sinkSpring;
  late List<EulerSpring> _bounceSprings;

  Duration _lastTick = Duration.zero;
  bool _hasLayout = false;
  bool _pressed = false;
  bool _dragging = false;
  double _lastWidth = 0.0;
  double _tabWidth = 1.0;
  double _targetX = 0.0;
  int _pressedTabIndex = -1;
  int _hoverTabIndex = 0;

  @override
  void initState() {
    super.initState();
    _hoverTabIndex = widget.selectedIndex;
    _xSpring = EulerSpring(value: 0.0, stiffness: 520.0, damping: 40.0);
    _stretchSpring = EulerSpring(value: 0.0, stiffness: 520.0, damping: 44.0);
    _pressSpring = EulerSpring(value: 0.0, stiffness: 900.0, damping: 46.0);
    _sinkSpring = EulerSpring(value: 0.0, stiffness: 900.0, damping: 46.0);
    _bounceSprings = List<EulerSpring>.generate(
      widget.tabs.length,
      (_) => EulerSpring(value: 0.0, stiffness: 340.0, damping: 15.0),
    );
    _ticker = createTicker(_onTick);
  }

  @override
  void didUpdateWidget(LiquidGlassDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.tabs.length != _bounceSprings.length) {
      _bounceSprings = List<EulerSpring>.generate(
        widget.tabs.length,
        (_) => EulerSpring(value: 0.0, stiffness: 340.0, damping: 15.0),
      );
    }
    if (!_dragging && widget.selectedIndex != oldWidget.selectedIndex) {
      _hoverTabIndex = widget.selectedIndex;
      if (_hasLayout) {
        _targetX = widget.selectedIndex * _tabWidth;
      }
      _triggerIconBounce(widget.selectedIndex);
      _ensureTicking();
    }
  }

  void _triggerIconBounce(int index) {
    if (index >= 0 && index < _bounceSprings.length) {
      _bounceSprings[index].value = 0.0;
      _bounceSprings[index].velocity = 2.85; // ~1.0 -> 1.18 -> 1.0 on (340, 15)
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

    final settledX = _xSpring.step(_targetX, dt);
    final dist = (_targetX - _xSpring.value).abs();
    final speed = _xSpring.velocity.abs();
    final inFlight = dist > 1.5 || speed > 18.0;

    final stretchTarget = (speed / _stretchSpeed).clamp(0.0, _stretchMax);
    final settledStretch = _stretchSpring.step(stretchTarget, dt);

    final pressTarget = (_pressed || _dragging || inFlight) ? 1.0 : 0.0;
    final settledPress = _pressSpring.step(pressTarget, dt);

    final sinkTarget = _pressed ? 1.0 : 0.0;
    final settledSink = _sinkSpring.step(sinkTarget, dt);

    var settledBounces = true;
    for (final s in _bounceSprings) {
      if (!s.step(0.0, dt)) {
        settledBounces = false;
      }
    }

    if (mounted) setState(() {});

    if (!_pressed &&
        !_dragging &&
        settledX &&
        settledStretch &&
        settledPress &&
        settledSink &&
        settledBounces) {
      _ticker.stop();
    }
  }

  int _tabIndexAtX(double localX) {
    final innerW = (_lastWidth - _dockPad * 2).clamp(1.0, double.infinity);
    final tabW = innerW / widget.tabs.length;
    return ((localX - _dockPad) / tabW)
        .floor()
        .clamp(0, widget.tabs.length - 1);
  }

  void _updateDragX(double localX) {
    final innerW = (_lastWidth - _dockPad * 2).clamp(1.0, double.infinity);
    final maxPillX = (innerW - _tabWidth).clamp(0.0, double.infinity);
    final centeredLeft = (localX - _dockPad - _tabWidth / 2).clamp(0.0, maxPillX);
    final nextHover = _tabIndexAtX(localX);
    if (nextHover != _hoverTabIndex) {
      HapticFeedback.selectionClick();
      _hoverTabIndex = nextHover;
      _pressedTabIndex = nextHover;
    }
    _targetX = centeredLeft;
    _ensureTicking();
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_lastWidth <= 0) return;
    _pressed = true;
    _dragging = true;
    final idx = _tabIndexAtX(event.localPosition.dx);
    _pressedTabIndex = idx;
    _hoverTabIndex = idx;
    // On initial press keep gliding smoothly toward tapped tab or follow drag.
    _targetX = idx * _tabWidth;
    _ensureTicking();
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!_dragging || _lastWidth <= 0) return;
    _updateDragX(event.localPosition.dx);
  }

  void _onPointerUpOrCancel() {
    if (!_pressed && !_dragging) return;
    _pressed = false;
    _dragging = false;
    final snapped = _hoverTabIndex.clamp(0, widget.tabs.length - 1);
    _targetX = snapped * _tabWidth;
    _pressedTabIndex = -1;
    if (snapped != widget.selectedIndex) {
      HapticFeedback.selectionClick();
      _triggerIconBounce(snapped);
      widget.onChanged(snapped);
    } else {
      _triggerIconBounce(snapped);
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
    final tabCount = widget.tabs.length;
    final press = _pressSpring.value.clamp(0.0, 1.0);
    final stretch = _stretchSpring.value.clamp(0.0, _stretchMax);
    final sink = _sinkSpring.value.clamp(0.0, 1.0);
    final labelFactor = (1.0 - widget.minimized).clamp(0.0, 1.0);
    final dockHeight =
        _dockMinHeight + (_dockRestHeight - _dockMinHeight) * labelFactor;
    final pillHeight = dockHeight - _dockPad * 2;
    final pillRadius = pillHeight / 2;

    final scaleX = (1.0 + press * _pressSwell) * (1.0 + stretch);
    final scaleY = (1.0 + press * _pressSwell) / (1.0 + stretch * 0.45);
    final outerOpacity = (0.45 * (widget.glassStrength / 0.64)).clamp(0.18, 0.72);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: LayoutBuilder(
        builder: (context, constraints) {
          _lastWidth = constraints.maxWidth;
          final innerW =
              (constraints.maxWidth - _dockPad * 2).clamp(1.0, double.infinity);
          final tabWidth = innerW / tabCount;
          if (!_hasLayout || (_tabWidth - tabWidth).abs() > 0.5) {
            _tabWidth = tabWidth;
            if (!_hasLayout) {
              _hasLayout = true;
              _targetX = widget.selectedIndex * tabWidth;
              _xSpring.snap(_targetX);
            } else if (!_dragging) {
              _targetX = widget.selectedIndex * tabWidth;
              _xSpring.snap(_targetX);
            }
          }

          final pillLeft = _dockPad +
              _xSpring.value.clamp(0.0, (innerW - tabWidth).clamp(0.0, double.infinity));

          return Listener(
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: (_) => _onPointerUpOrCancel(),
            onPointerCancel: (_) => _onPointerUpOrCancel(),
            child: LiquidGlassSurface(
              height: dockHeight,
              borderRadius: dockHeight / 2,
              glassStrength: widget.glassStrength,
              fillOpacity: outerOpacity,
              refraction: 12.0,
              shadows: const <BoxShadow>[
                BoxShadow(
                  color: Color(0x290A0F28),
                  blurRadius: 48,
                  offset: Offset(0, 20),
                ),
                BoxShadow(
                  color: Color(0x140A0F28),
                  blurRadius: 12,
                  offset: Offset(0, 4),
                ),
              ],
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.centerLeft,
                children: [
                  // Optical Liquid Glass Pill (`46px` rest, swells `1.12x` + clear on glide)
                  Positioned(
                    left: pillLeft,
                    top: _dockPad,
                    bottom: _dockPad,
                    width: tabWidth,
                    child: Transform.scale(
                      scaleX: scaleX,
                      scaleY: scaleY,
                      child: press > 0.08
                          ? LiquidGlassSurface(
                              borderRadius: pillRadius,
                              glassStrength: 0.14,
                              interactive: press,
                              refraction: 14.0,
                              fillOpacity: (0.08 * press + 0.04 * (1 - press)),
                              accentWetColor: const Color(0xFF007AFF),
                              shadows: <BoxShadow>[
                                BoxShadow(
                                  color: const Color(0xFF007AFF)
                                      .withValues(alpha: 0.16 * press),
                                  blurRadius: 14,
                                ),
                              ],
                              child: const SizedBox.expand(),
                            )
                          : DecoratedBox(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(pillRadius),
                                color: const Color(0x14000000),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.45),
                                  width: 0.5,
                                ),
                              ),
                            ),
                    ),
                  ),
                  // Dock Tabs
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: _dockPad),
                    child: Row(
                      children: [
                        for (var i = 0; i < tabCount; i++)
                          Expanded(
                            child: _DockTabItem(
                              tab: widget.tabs[i],
                              selected: _dragging
                                  ? (_hoverTabIndex == i)
                                  : (widget.selectedIndex == i),
                              labelFactor: labelFactor,
                              sinkScale: (_pressed && _pressedTabIndex == i)
                                  ? 1.0 - (1.0 - _tabSinkScale) * sink
                                  : 1.0,
                              bounceScale:
                                  1.0 + _bounceSprings[i].value.clamp(-0.08, 0.22),
                              onTap: () {
                                _hoverTabIndex = i;
                                _targetX = i * _tabWidth;
                                _triggerIconBounce(i);
                                _ensureTicking();
                                HapticFeedback.selectionClick();
                                widget.onChanged(i);
                              },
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
      ),
    );
  }
}

class _DockTabItem extends StatelessWidget {
  const _DockTabItem({
    required this.tab,
    required this.selected,
    required this.labelFactor,
    required this.sinkScale,
    required this.bounceScale,
    required this.onTap,
  });

  final LiquidGlassDockTab tab;
  final bool selected;
  final double labelFactor;
  final double sinkScale;
  final double bounceScale;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? const Color(0xFF007AFF) : const Color(0xD93C3C43);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Transform.scale(
        scale: sinkScale,
        child: SizedBox(
          height: 46,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Transform.scale(
                scale: bounceScale,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Icon(tab.icon, size: 22, color: color),
                    if (tab.badgeCount > 0)
                      Positioned(
                        right: -9,
                        top: -4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFE5484D),
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: Text(
                            '${tab.badgeCount}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (labelFactor > 0.05)
                ClipRect(
                  child: Align(
                    alignment: Alignment.topCenter,
                    heightFactor: labelFactor,
                    child: Opacity(
                      opacity: labelFactor,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 1.5),
                        child: Text(
                          tab.label,
                          maxLines: 1,
                          overflow: TextOverflow.clip,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: color,
                            letterSpacing: 0,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
