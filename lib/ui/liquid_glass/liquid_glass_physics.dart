/// Sub-stepped semi-implicit Euler spring matching the 240Hz Liquid Glass
/// physics kernel (`dt <= 1/240s` for numerical stability across 60..240Hz).
class EulerSpring {
  EulerSpring({
    this.value = 0.0,
    this.velocity = 0.0,
    required this.stiffness,
    required this.damping,
  });

  double value;
  double velocity;
  final double stiffness;
  final double damping;

  static const double _maxSubStep = 1.0 / 240.0;

  void snap(double target) {
    value = target;
    velocity = 0.0;
  }

  /// Advances the spring toward [target] over [dtSeconds] using 240Hz sub-steps.
  /// Returns `true` when settled within tolerance.
  bool step(double target, double dtSeconds) {
    final clampedDt = dtSeconds.clamp(0.0, 0.05);
    if (clampedDt <= 0) return isSettled(target);

    var remaining = clampedDt;
    while (remaining > 0.0) {
      final dt = remaining > _maxSubStep ? _maxSubStep : remaining;
      final force = (target - value) * stiffness - velocity * damping;
      velocity += force * dt;
      value += velocity * dt;
      remaining -= dt;
    }

    if (isSettled(target)) {
      value = target;
      velocity = 0.0;
      return true;
    }
    return false;
  }

  bool isSettled(double target) =>
      (target - value).abs() < 0.001 && velocity.abs() < 0.005;
}
