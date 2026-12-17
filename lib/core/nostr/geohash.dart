/// Pure-Dart Geohash encoder/decoder for location-based Nostr channels.
abstract final class Geohash {
  static const String _base32 = '0123456789bcdefghjkmnpqrstuvwxyz';

  static bool isValid(String hash) {
    if (hash.isEmpty || hash.length > 12) return false;
    final lower = hash.toLowerCase();
    for (var i = 0; i < lower.length; i++) {
      if (!_base32.contains(lower[i])) return false;
    }
    return true;
  }

  static String encode(double latitude, double longitude, {int precision = 5}) {
    if (latitude < -90 || latitude > 90) {
      throw ArgumentError.value(latitude, 'latitude', 'Must be in [-90, 90]');
    }
    if (longitude < -180 || longitude > 180) {
      throw ArgumentError.value(longitude, 'longitude', 'Must be in [-180, 180]');
    }
    if (precision < 1 || precision > 12) {
      throw ArgumentError.value(precision, 'precision', 'Must be in [1, 12]');
    }

    var latMin = -90.0;
    var latMax = 90.0;
    var lonMin = -180.0;
    var lonMax = 180.0;
    var evenBit = true;
    var bit = 0;
    var ch = 0;
    final out = StringBuffer();

    while (out.length < precision) {
      if (evenBit) {
        final mid = (lonMin + lonMax) / 2;
        if (longitude >= mid) {
          ch = (ch << 1) | 1;
          lonMin = mid;
        } else {
          ch <<= 1;
          lonMax = mid;
        }
      } else {
        final mid = (latMin + latMax) / 2;
        if (latitude >= mid) {
          ch = (ch << 1) | 1;
          latMin = mid;
        } else {
          ch <<= 1;
          latMax = mid;
        }
      }
      evenBit = !evenBit;
      bit++;
      if (bit == 5) {
        out.write(_base32[ch]);
        bit = 0;
        ch = 0;
      }
    }
    return out.toString();
  }

  static ({double minLat, double maxLat, double minLon, double maxLon})
      decodeBounds(String hash) {
    if (!isValid(hash)) {
      throw ArgumentError.value(hash, 'hash', 'Invalid geohash string');
    }
    var latMin = -90.0;
    var latMax = 90.0;
    var lonMin = -180.0;
    var lonMax = 180.0;
    var evenBit = true;

    for (final rune in hash.toLowerCase().runes) {
      final idx = _base32.indexOf(String.fromCharCode(rune));
      for (var mask = 16; mask >= 1; mask >>= 1) {
        if (evenBit) {
          final mid = (lonMin + lonMax) / 2;
          if ((idx & mask) != 0) {
            lonMin = mid;
          } else {
            lonMax = mid;
          }
        } else {
          final mid = (latMin + latMax) / 2;
          if ((idx & mask) != 0) {
            latMin = mid;
          } else {
            latMax = mid;
          }
        }
        evenBit = !evenBit;
      }
    }
    return (minLat: latMin, maxLat: latMax, minLon: lonMin, maxLon: lonMax);
  }

  static ({double latitude, double longitude}) decodeCenter(String hash) {
    final b = decodeBounds(hash);
    return (
      latitude: (b.minLat + b.maxLat) / 2,
      longitude: (b.minLon + b.maxLon) / 2,
    );
  }

  static List<String> neighbors(String hash) {
    final b = decodeBounds(hash);
    final lat = (b.minLat + b.maxLat) / 2;
    final lon = (b.minLon + b.maxLon) / 2;
    final dLat = b.maxLat - b.minLat;
    final dLon = b.maxLon - b.minLon;
    final p = hash.length;
    final results = <String>{};
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        if (dx == 0 && dy == 0) continue;
        final nLat = (lat + dy * dLat).clamp(-89.999999, 89.999999);
        var nLon = lon + dx * dLon;
        if (nLon > 180.0) nLon -= 360.0;
        if (nLon < -180.0) nLon += 360.0;
        results.add(encode(nLat, nLon, precision: p));
      }
    }
    return results.toList(growable: false);
  }
}
