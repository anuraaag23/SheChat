import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/shechat_controller.dart';
import '../../core/nostr/geohash.dart';

class _WorldGeoHub {
  const _WorldGeoHub(this.city, this.region, this.geohash, this.lat, this.lon);
  final String city;
  final String region;
  final String geohash;
  final double lat;
  final double lon;
}

const List<_WorldGeoHub> _worldHubs = <_WorldGeoHub>[
  _WorldGeoHub('New York', 'North America', 'dr5ru', 40.7128, -74.0060),
  _WorldGeoHub('San Francisco', 'North America', '9q8yy', 37.7749, -122.4194),
  _WorldGeoHub('London', 'Europe', 'gcpvj', 51.5072, -0.1276),
  _WorldGeoHub('Berlin', 'Europe', 'u33db', 52.5200, 13.4050),
  _WorldGeoHub('Delhi', 'Asia', 'ttnfv', 28.6139, 77.2090),
  _WorldGeoHub('Mumbai', 'Asia', 'te7ud', 19.0760, 72.8777),
  _WorldGeoHub('Tokyo', 'Asia', 'xn77h', 35.6762, 139.6503),
  _WorldGeoHub('Singapore', 'Asia', 'w21zt', 1.3521, 103.8198),
  _WorldGeoHub('Sydney', 'Oceania', 'r3gx2', -33.8688, 151.2093),
];

Future<void> showGeohashPickerSheet(
  BuildContext context,
  SheChatController controller,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFFF2F2F7),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => _GeohashPickerSheetBody(controller: controller),
  );
}

class _GeohashPickerSheetBody extends StatefulWidget {
  const _GeohashPickerSheetBody({required this.controller});
  final SheChatController controller;

  @override
  State<_GeohashPickerSheetBody> createState() => _GeohashPickerSheetBodyState();
}

class _GeohashPickerSheetBodyState extends State<_GeohashPickerSheetBody> {
  final TextEditingController _geoCtrl = TextEditingController(text: 'ttnfv');
  final TextEditingController _latCtrl = TextEditingController(text: '28.6139');
  final TextEditingController _lonCtrl = TextEditingController(text: '77.2090');
  int _precision = 5;
  List<String> _nearestRelays = const <String>[];

  @override
  void initState() {
    super.initState();
    unawaited(_refreshNearestRelays());
  }

  @override
  void dispose() {
    _geoCtrl.dispose();
    _latCtrl.dispose();
    _lonCtrl.dispose();
    super.dispose();
  }

  void _updateFromLatLon() {
    final lat = double.tryParse(_latCtrl.text.trim());
    final lon = double.tryParse(_lonCtrl.text.trim());
    if (lat == null || lon == null || lat < -90 || lat > 90 || lon < -180 || lon > 180) {
      return;
    }
    final hash = Geohash.encode(lat, lon, precision: _precision);
    _geoCtrl.text = hash;
    unawaited(_refreshNearestRelays());
  }

  Future<void> _refreshNearestRelays() async {
    final h = _geoCtrl.text.trim().toLowerCase();
    if (!Geohash.isValid(h)) return;
    final relays = await widget.controller.closestRelaysForGeohash(h);
    if (mounted) {
      setState(() => _nearestRelays = relays);
    }
  }

  @override
  Widget build(BuildContext context) {
    final h = _geoCtrl.text.trim().toLowerCase();
    final valid = Geohash.isValid(h);
    final precisionLabel = switch (_precision) {
      <= 2 => 'Country (~1250 km)',
      3 => 'Province (~156 km)',
      4 => 'Metro (~39 km)',
      5 => 'City (~4.9 km)',
      _ => 'District (~1.2 km)',
    };

    return Padding(
      padding: EdgeInsets.fromLTRB(
        18,
        14,
        18,
        MediaQuery.viewInsetsOf(context).bottom +
            MediaQuery.paddingOf(context).bottom +
            20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0x333C3C43),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Worldwide Geohash Channels',
              style: TextStyle(
                fontSize: 21,
                fontWeight: FontWeight.w700,
                color: Colors.black,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'Pick a city hub or coordinates · Routed over 346 global Nostr relays',
              style: TextStyle(fontSize: 13, color: Color(0xBF3C3C43)),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final hub in _worldHubs)
                  ActionChip(
                    backgroundColor: Colors.white,
                    side: BorderSide(
                      color: h == hub.geohash
                          ? const Color(0xFF007AFF)
                          : const Color(0x22000000),
                    ),
                    label: Text(
                      '${hub.city} (#${hub.geohash})',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: h == hub.geohash
                            ? const Color(0xFF007AFF)
                            : Colors.black87,
                      ),
                    ),
                    onPressed: () {
                      _latCtrl.text = hub.lat.toStringAsFixed(4);
                      _lonCtrl.text = hub.lon.toStringAsFixed(4);
                      _geoCtrl.text = Geohash.encode(
                        hub.lat,
                        hub.lon,
                        precision: _precision,
                      );
                      unawaited(_refreshNearestRelays());
                    },
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _latCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            signed: true,
                            decimal: true,
                          ),
                          onChanged: (_) => _updateFromLatLon(),
                          decoration: const InputDecoration(
                            labelText: 'Latitude',
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _lonCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            signed: true,
                            decimal: true,
                          ),
                          onChanged: (_) => _updateFromLatLon(),
                          decoration: const InputDecoration(
                            labelText: 'Longitude',
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Reach Radius',
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                      ),
                      Text(
                        precisionLabel,
                        style: const TextStyle(fontSize: 13, color: Color(0xFF007AFF)),
                      ),
                    ],
                  ),
                  Slider(
                    value: _precision.toDouble(),
                    min: 2,
                    max: 6,
                    divisions: 4,
                    onChanged: (v) {
                      setState(() => _precision = v.round());
                      _updateFromLatLon();
                    },
                  ),
                  TextField(
                    controller: _geoCtrl,
                    onChanged: (_) => unawaited(_refreshNearestRelays()),
                    decoration: const InputDecoration(
                      prefixText: '#geo-',
                      labelText: 'Geohash room code',
                      isDense: true,
                    ),
                  ),
                  if (_nearestRelays.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(
                      'Nearest relays: ${_nearestRelays.take(3).map((u) => u.replaceFirst('wss://', '')).join(' · ')}',
                      style: const TextStyle(fontSize: 11.5, color: Color(0x993C3C43)),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF007AFF),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(24),
                  ),
                ),
                onPressed: valid
                    ? () {
                        Navigator.of(context).pop();
                        unawaited(widget.controller.submitInput('/geo $h'));
                      }
                    : null,
                child: Text(
                  valid ? 'Join #geo-$h' : 'Enter valid Geohash',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
