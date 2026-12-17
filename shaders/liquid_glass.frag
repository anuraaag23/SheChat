#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uCornerRadius;
uniform float uRefraction;
uniform float uGlassStrength;
uniform float uInteractive;
uniform float uDpr;

uniform sampler2D uTexture;

out vec4 fragColor;

float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

float smootherstep(float t) {
  float c = clamp(t, 0.0, 1.0);
  return c * c * c * (c * (c * 6.0 - 15.0) + 10.0);
}

void main() {
  vec2 fragCoord = FlutterFragCoord().xy;
  vec2 safeSize = max(uSize, vec2(1.0));
  vec2 uv = fragCoord / safeSize;

#ifdef IMPELLER_TARGET_OPENGLES
  uv.y = 1.0 - uv.y;
#endif

  vec2 halfBox = safeSize * 0.5;
  vec2 centerPos = fragCoord - halfBox;
  float r = clamp(uCornerRadius, 1.0, min(halfBox.x, halfBox.y));
  float dist = sdRoundedBox(centerPos, halfBox, r);

  if (dist > 0.5) {
    fragColor = texture(uTexture, clamp(uv, vec2(0.001), vec2(0.999)));
    return;
  }

  float dpr = max(uDpr, 1.0);
  float bezel = clamp(min(halfBox.x, halfBox.y) * 0.65, 8.0 * dpr, 24.0 * dpr);
  float depth = max(0.0, -dist);
  float edgeT = clamp(1.0 - (depth / bezel), 0.0, 1.0);

  vec2 eps = vec2(dpr, 0.0);
  float dx = sdRoundedBox(centerPos + eps.xy, halfBox, r) - sdRoundedBox(centerPos - eps.xy, halfBox, r);
  float dy = sdRoundedBox(centerPos + eps.yx, halfBox, r) - sdRoundedBox(centerPos - eps.yx, halfBox, r);
  vec2 normal = normalize(vec2(dx, dy) + vec2(1e-5));

  // Snell's law LIP edge refraction displacement.
  float domeSlope = smootherstep(edgeT);
  float dispPx = domeSlope * uRefraction * mix(1.0, 1.65, uInteractive);
  vec2 dispUv = (normal * dispPx) / safeSize;
#ifdef IMPELLER_TARGET_OPENGLES
  dispUv.y = -dispUv.y;
#endif

  vec2 sampleUv = clamp(uv - dispUv, vec2(0.002), vec2(0.998));
  vec3 col = texture(uTexture, sampleUv).rgb;

  // 180% vibrancy saturation boost.
  float luma = dot(col, vec3(0.2126, 0.7152, 0.0722));
  col = mix(vec3(luma), col, mix(1.30, 1.80, uGlassStrength));

  // -60 deg directional Fresnel specular rim highlight.
  float theta = atan(normal.y, normal.x);
  float lightAngle = -1.0471975;
  float directional = pow(max(0.0, cos(theta - lightAngle)), 2.0);
  float rimFactor = exp(-(depth / dpr) * 0.48);
  float specular = directional * rimFactor * mix(0.32, 0.75, uInteractive);

  // Subtle milky glass tint at rest; melts clear during touch/flight.
  float whiteTint = mix(0.46 * uGlassStrength, 0.08, uInteractive);
  col = mix(col, vec3(1.0), whiteTint);
  col += vec3(specular);

  fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}
