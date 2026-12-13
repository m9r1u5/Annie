import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../config.dart';
import '../utils/geo.dart';
import 'map_pack_service.dart';
import 'offline_router.dart';
import 'settings.dart';
import 'zones.dart';

class Maneuver {
  final int type;
  final String instruction; // English text from the server, for display
  final List<String> streets;
  final double lengthM;
  final double timeS;
  final int beginIndex;
  final int roundaboutExit;
  const Maneuver({
    required this.type,
    required this.instruction,
    required this.streets,
    required this.lengthM,
    required this.timeS,
    required this.beginIndex,
    required this.roundaboutExit,
  });

  String get street => streets.isEmpty ? '' : streets.first;
}

class RouteResult {
  final List<GeoPoint> points;
  final List<Maneuver> maneuvers;
  final double totalM;
  final double totalS;
  final List<double> cum;

  /// Parts of this route that pass through your avoid zones (empty = safe).
  List<ZoneHit> hits = const [];

  /// Extra warnings, e.g. "Your destination is inside ...".
  List<String> notes = const [];

  bool get passesZones => hits.isNotEmpty;

  /// Main road(s) this route uses, e.g. "N1 · R59" (by distance driven on them).
  String get via {
    final byLen = <String, double>{};
    for (final m in maneuvers) {
      if (m.streets.isEmpty || m.lengthM <= 0) continue;
      // Prefer route numbers like N1 / R59 / M1 when the road has one.
      final ref = m.streets.firstWhere((s) => RegExp(r'^[NRM]\d+').hasMatch(s), orElse: () => m.streets.first);
      byLen[ref] = (byLen[ref] ?? 0) + m.lengthM;
    }
    final top = byLen.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return top.take(2).map((e) => e.key).join(' · ');
  }

  /// True if this route was planned on the phone (no internet needed).
  bool plannedOffline = false;

  /// The request that produced this route (used to fetch lane guidance).
  Map<String, dynamic>? request;

  /// Lane guidance along the route (filled in by [RoutingService.fetchLanes]).
  List<LanePoint> lanes = const [];

  RouteResult(this.points, this.maneuvers, this.totalM, this.totalS)
      : cum = cumulativeDistances(points);
}

/// One lane at a junction: its arrows and whether it's a good lane for your route.
class Lane {
  final List<String> arrows; // e.g. ["left", "straight"]
  final bool good;
  const Lane(this.arrows, this.good);
}

/// Lane guidance at a point on the route.
class LanePoint {
  final double alongM; // distance from the start of the route
  final List<Lane> lanes;
  const LanePoint(this.alongM, this.lanes);

  /// Only worth showing when some lanes are wrong for your route.
  bool get matters => lanes.any((l) => !l.good) && lanes.any((l) => l.good);
}

class RoutingException implements Exception {
  final String message;
  final bool offline;
  RoutingException(this.message, {this.offline = false});
  @override
  String toString() => message;
}

/// Routes with Valhalla. Valhalla is used because it supports avoid areas
/// (exclude_polygons), toll/highway/gravel options, and can later run
/// on the phone for fully offline routing.
class RoutingService {
  RoutingService(this.settings);
  final Settings settings;

  /// Offline routing data on the phone (set at start-up).
  MapPackService? packs;
  bool _lastOffline = false;

  /// How wide to look for a highway near a "stay on the highway" via town.
  static const highwayViaM = 15000;

  /// "Stay on the highway" looks for the best spot within this distance of the town.
  static const highwayPickM = 10000.0;
  final Map<String, ViaPoint> _hwPick = {};

  /// For each "stay on the highway" town, picks the spot on the road towards
  /// the town (within 10 km of it) from where the rest of the trip is
  /// quickest, e.g. the N3/N2 interchange for Durban, so you never go further in.
  Future<List<GeoPoint>> _pickHighwayVias(GeoPoint from, GeoPoint to, List<GeoPoint> vias) async {
    bool open(GeoPoint v) => v is ViaPoint && v.highway && v.heading == null;
    if (!vias.any(open)) return vias;
    String k(GeoPoint g) => '${g.lat.toStringAsFixed(4)},${g.lon.toStringAsFixed(4)}';
    final out = <GeoPoint>[];
    for (var i = 0; i < vias.length; i++) {
      final v = vias[i];
      if (!open(v)) {
        out.add(v);
        continue;
      }
      final prev = i == 0 ? from : vias[i - 1];
      final next = i == vias.length - 1 ? to : vias[i + 1];
      final key = '${i == 0 ? '' : k(prev)}|${k(v)}|${k(next)}';
      final pick = _hwPick[key] ?? await _pickHighwayPoint(prev, v, next);
      if (pick != null) {
        _hwPick[key] = pick;
        out.add(pick);
      } else {
        out.add(v);
      }
    }
    return out;
  }

  Future<ViaPoint?> _pickHighwayPoint(GeoPoint prev, GeoPoint v, GeoPoint next) async {
    try {
      final inbound = _parse(await _post(_body(prev, v, null)));
      final pts = inbound.points, cum = inbound.cum;
      final tAt = _timesAlong(inbound);
      var cands = <int>[];
      var last = -1e9;
      for (var i = 1; i < pts.length - 1; i++) {
        if (distanceM(pts[i], v) > highwayPickM || cum[i] - last < 1000) continue;
        cands.add(i);
        last = cum[i];
      }
      if (cands.isEmpty) return null;
      if (cands.length > 12) {
        final step = cands.length / 12;
        cands = [for (var j = 0; j < 12; j++) cands[(j * step).floor()]];
      }
      ViaPoint? best;
      var bestT = double.infinity;
      for (final i in cands) {
        final h = bearingDeg(pts[i], pts[i + 1]);
        try {
          final r = _parse(await _post(_body(pts[i], next, h)));
          final total = tAt[i] + r.totalS;
          if (total < bestT) {
            bestT = total;
            best = ViaPoint(pts[i].lat, pts[i].lon, highway: true, heading: h);
          }
        } on RoutingException catch (e) {
          if (e.offline) rethrow;
        } catch (_) {}
      }
      return best;
    } on RoutingException catch (e) {
      if (e.offline) rethrow;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Seconds from the start to each point of [r] (from its turn-by-turn times).
  List<double> _timesAlong(RouteResult r) {
    final t = List<double>.filled(r.points.length, 0);
    final ms = r.maneuvers;
    for (var m = 0; m < ms.length; m++) {
      final a = ms[m].beginIndex.clamp(0, r.points.length - 1);
      final b = (m + 1 < ms.length ? ms[m + 1].beginIndex : r.points.length - 1).clamp(a, r.points.length - 1);
      final base = t[a];
      final len = r.cum[b] - r.cum[a];
      for (var i = a + 1; i <= b; i++) {
        t[i] = base + (len <= 0 ? 0 : ms[m].timeS * (r.cum[i] - r.cum[a]) / len);
      }
    }
    return t;
  }

  /// A "via" town counts as passed if the route comes this close to it anyway.
  /// Big cities have their highways several km from the centre (Durban: N2/N3
  /// at EB Cloete), so routing to the centre would drive you into town.
  static const passByM = 8000.0;
  final Map<String, bool> _viaOnWay = {};

  /// Leaves out via towns your route already passes without them, so you
  /// stay on the highway past a city instead of driving into it.
  Future<List<GeoPoint>> _passVias(GeoPoint from, GeoPoint to, List<GeoPoint> vias, double? headingDeg) async {
    if (vias.isEmpty) return vias;
    String k(GeoPoint g) => '${g.lat.toStringAsFixed(4)},${g.lon.toStringAsFixed(4)}';
    var keep = List<GeoPoint>.of(vias);
    for (final v in vias) {
      if (v is ViaPoint && v.highway) continue; // you chose the highway: keep it
      final key = '${k(to)}|${k(v)}';
      var onWay = _viaOnWay[key];
      if (onWay == null) {
        try {
          final others = keep.where((x) => !identical(x, v)).toList();
          final r = _parse(await _post(_body(from, to, headingDeg, vias: others)));
          onWay = snapToLine(r.points, v).offRouteM <= passByM;
        } catch (_) {
          onWay = false;
        }
        _viaOnWay[key] = onWay;
      }
      if (onWay) keep = keep.where((x) => !identical(x, v)).toList();
    }
    return keep;
  }

  /// Finds a route that stays out of your active avoid zones.
  /// If that's impossible, returns the best route anyway with [RouteResult.hits]
  /// filled in so the app can warn you before you drive.
  Future<RouteResult> route(GeoPoint from, GeoPoint to, {double? headingDeg, List<GeoPoint> vias = const []}) async {
    vias = await _passVias(from, to, vias, headingDeg);
    vias = await _pickHighwayVias(from, to, vias);
    final zones = settings.activeZones();
    final notes = <String>[];
    // A zone around your start or destination can't be avoided completely.
    final excludable = <ActiveZone>[];
    for (final z in zones) {
      if (z.contains(from)) {
        notes.add('You are starting inside "${z.zone.name}".');
      } else if (z.contains(to)) {
        notes.add('Your destination is inside "${z.zone.name}".');
      } else if (vias.any(z.contains)) {
        notes.add('A town you chose to drive through is inside "${z.zone.name}".');
      } else {
        excludable.add(z);
      }
    }

    RouteResult? result;
    if (excludable.isNotEmpty) {
      try {
        final body = _body(from, to, headingDeg, exclude: excludable, vias: vias);
        result = _parse(await _postVia(body));
        result.request = body;
      } on RoutingException catch (e) {
        if (e.offline) rethrow;
        // Could not avoid every zone (or the zones are too big for the
        // server). Try a few ordinary routes and keep the safest.
        result = null;
      }
    }
    if (result == null) {
      final body = _body(from, to, headingDeg, alternates: zones.isEmpty ? 0 : 2, vias: vias);
      final j = await _postVia(body);
      final options = <RouteResult>[_parse(j)..request = (Map.of(body)..remove('alternates'))];
      for (final alt in (j['alternates'] as List?) ?? const []) {
        try {
          options.add(_parse(alt as Map<String, dynamic>));
        } catch (_) {}
      }
      RouteResult? best;
      var bestM = double.infinity;
      for (final o in options) {
        final hits = findZoneHits(o.points, zones);
        final m = hits.fold<double>(0, (a, h) => a + h.metres);
        if (m < bestM - 50 || (best != null && (m - bestM).abs() <= 50 && o.totalS < best.totalS)) {
          best = o;
          bestM = m;
        }
      }
      result = best!;
    }
    result.hits = findZoneHits(result.points, zones);
    result.notes = notes;
    result.plannedOffline = _lastOffline;
    return result;
  }

  /// Turn-by-turn route that follows [path] (e.g. TomTom's faster route).
  /// Returns null if the result doesn't match the path well enough.
  Future<RouteResult?> routeAlong(List<GeoPoint> path, {double? headingDeg}) async {
    if (path.length < 2) return null;
    final total = cumulativeDistances(path).last;
    try {
      final body = alongBody(path, headingDeg: headingDeg);
      final r = _parse(await _post(body));
      r.request = body;
      // Must be close to the path we asked for (within 15% length).
      if ((r.totalM - total).abs() > total * 0.15 + 300) return null;
      final zones = settings.activeZones();
      r.hits = findZoneHits(r.points, zones);
      if (r.hits.isNotEmpty) return null;
      return r;
    } catch (_) {
      return null;
    }
  }

  /// A request that makes the router follow [path] (through-points along it).
  Map<String, dynamic> alongBody(List<GeoPoint> path, {double? headingDeg}) {
    final cum = cumulativeDistances(path);
    final total = cum.last;
    final locations = <Map<String, dynamic>>[];
    final start = <String, dynamic>{'lat': path.first.lat, 'lon': path.first.lon};
    if (headingDeg != null) {
      start['heading'] = headingDeg.round();
      start['heading_tolerance'] = 45;
    }
    locations.add(start);
    // A point every ~5 km (at most 12), skipping the first and last 500 m.
    final count = (total / 5000).floor().clamp(1, 12);
    var j = 0;
    for (var k = 1; k <= count; k++) {
      final target = total * k / (count + 1);
      if (target < 500 || total - target < 500) continue;
      while (j < cum.length - 2 && cum[j + 1] < target) {
        j++;
      }
      final a = path[j], b = path[j + 1];
      locations.add({
        'lat': a.lat,
        'lon': a.lon,
        'type': 'through',
        'heading': bearingDeg(a, b).round(),
        'heading_tolerance': 45,
      });
    }
    locations.add({'lat': path.last.lat, 'lon': path.last.lon});
    return _body(path.first, path.last, headingDeg, locations: locations);
  }

  /// Up to 3 different routes to choose from, safest first then quickest.
  Future<List<RouteResult>> routeOptions(GeoPoint from, GeoPoint to,
      {double? headingDeg, List<GeoPoint> vias = const []}) async {
    vias = await _passVias(from, to, vias, headingDeg);
    vias = await _pickHighwayVias(from, to, vias);
    final zones = settings.activeZones();
    final notes = <String>[];
    final excludable = <ActiveZone>[];
    for (final z in zones) {
      if (z.contains(from)) {
        notes.add('You are starting inside "${z.zone.name}".');
      } else if (z.contains(to)) {
        notes.add('Your destination is inside "${z.zone.name}".');
      } else if (vias.any(z.contains)) {
        notes.add('A town you chose to drive through is inside "${z.zone.name}".');
      } else {
        excludable.add(z);
      }
    }

    List<RouteResult> parseAll(Map<String, dynamic> j, Map<String, dynamic> body) {
      final main = _parse(j)..request = (Map.of(body)..remove('alternates'));
      final out = [main];
      for (final alt in (j['alternates'] as List?) ?? const []) {
        try {
          final r = _parse(alt as Map<String, dynamic>);
          r.request = alongBody(r.points, headingDeg: headingDeg); // for its lane guidance
          out.add(r);
        } catch (_) {}
      }
      return out;
    }

    var options = <RouteResult>[];
    if (excludable.isNotEmpty) {
      try {
        final body = _body(from, to, headingDeg, exclude: excludable, alternates: 2, vias: vias);
        options = parseAll(await _postVia(body), body);
      } on RoutingException catch (e) {
        if (e.offline) rethrow;
      }
    }
    if (options.isEmpty) {
      final body = _body(from, to, headingDeg, alternates: 2, vias: vias);
      options = parseAll(await _postVia(body), body);
    }
    // With via towns the router gives only one route: find other ways for
    // each stretch between stops (like TomTom's grey alternatives).
    if (vias.isNotEmpty && options.length == 1) {
      try {
        options.addAll(await _viaAlternatives(options.first, vias, headingDeg, excludable));
      } on RoutingException catch (_) {}
    }
    for (final o in options) {
      o.hits = findZoneHits(o.points, zones);
      o.notes = notes;
      o.plannedOffline = _lastOffline;
    }
    // Drop near-identical options (same length within 2% and same main roads).
    final unique = <RouteResult>[];
    for (final o in options) {
      if (unique.any((u) => (u.totalM - o.totalM).abs() < o.totalM * 0.02 && u.via == o.via && _samePath(u, o))) continue;
      unique.add(o);
    }
    unique.sort((a, b) {
      final za = a.hits.fold<double>(0, (s, h) => s + h.metres);
      final zb = b.hits.fold<double>(0, (s, h) => s + h.metres);
      if ((za > 0) != (zb > 0)) return za > 0 ? 1 : -1; // safe routes first
      return a.totalS.compareTo(b.totalS);
    });
    return unique.take(3).toList();
  }

  /// True if [a] and [b] follow (almost) the same roads.
  bool _samePath(RouteResult a, RouteResult b) {
    final step = math.max(1, a.points.length ~/ 150);
    var n = 0, near = 0;
    for (var i = 0; i < a.points.length; i += step) {
      n++;
      if (snapToLine(b.points, a.points[i]).offRouteM < 60) near++;
    }
    return n == 0 || near >= n * 0.97;
  }

  /// Other routes that still pass every via town: for each stretch between
  /// stops, asks the router for alternatives and swaps the best one in.
  Future<List<RouteResult>> _viaAlternatives(
      RouteResult main, List<GeoPoint> vias, double? headingDeg, List<ActiveZone> exclude) async {
    final pts = main.points;
    final cum = main.cum;
    if (pts.length < 3) return const [];
    // Where the route passes each via town, in order.
    final idx = <int>[0];
    for (final v in vias) {
      final sn = snapToLine(pts, v, from: idx.last);
      idx.add(math.max(idx.last, math.min(sn.segment + 1, pts.length - 1)));
    }
    idx.add(pts.length - 1);
    final cands = <(double, int, int, List<GeoPoint>)>[];
    for (var i = 0; i + 1 < idx.length; i++) {
      final a = idx[i], b = idx[i + 1];
      if (b <= a || cum[b] - cum[a] < 5000) continue;
      try {
        final heading = i == 0 ? headingDeg : bearingDeg(pts[a], pts[math.min(a + 1, b)]);
        final body = _body(pts[a], pts[b], heading, exclude: exclude, alternates: 2);
        final j = await _post(body);
        final primary = _parse(j);
        for (final alt in (j['alternates'] as List?) ?? const []) {
          final r = _parse(alt as Map<String, dynamic>);
          final extra = r.totalS - primary.totalS;
          if (extra > primary.totalS * 0.35 + 600) continue; // far too slow
          cands.add((extra, a, b, r.points));
        }
      } on RoutingException catch (e) {
        if (e.offline) rethrow;
      } catch (_) {}
    }
    cands.sort((x, y) => x.$1.compareTo(y.$1));
    final out = <RouteResult>[];
    for (final c in cands) {
      if (out.length >= 2) break;
      final (_, a, b, leg) = c;
      final path = [...pts.sublist(0, a + 1), ...leg.skip(1).take(leg.length - 2), ...pts.sublist(b)];
      final altStart = a, altEnd = a + leg.length - 1;
      final shift = (leg.length - 1) - (b - a);
      // Through points: where you pass each via town, plus a few along the
      // new stretch so the router follows it.
      final keep = <int>{};
      for (var k = 1; k < idx.length - 1; k++) {
        keep.add(idx[k] <= a ? idx[k] : idx[k] + shift);
      }
      final pcum = cumulativeDistances(path);
      final legLen = pcum[altEnd] - pcum[altStart];
      final want = math.min(10, 17 - keep.length);
      if (want > 0) {
        var next = pcum[altStart] + legLen / (want + 1);
        for (var k = altStart + 1; k < altEnd && keep.length < 17; k++) {
          if (pcum[k] >= next) {
            keep.add(k);
            next += legLen / (want + 1);
          }
        }
      }
      final through = keep.where((k) => k > 0 && k < path.length - 1).toList()..sort();
      final start = <String, dynamic>{'lat': path.first.lat, 'lon': path.first.lon};
      if (headingDeg != null) {
        start['heading'] = headingDeg.round();
        start['heading_tolerance'] = 45;
      }
      final locations = <Map<String, dynamic>>[
        start,
        for (final k in through)
          {
            'lat': path[k].lat,
            'lon': path[k].lon,
            'type': 'through',
            'heading': bearingDeg(path[k], path[k + 1]).round(),
            'heading_tolerance': 45,
          },
        {'lat': path.last.lat, 'lon': path.last.lon},
      ];
      try {
        final body = _body(path.first, path.last, headingDeg, exclude: exclude, locations: locations);
        final r = _parse(await _post(body));
        if ((r.totalM - pcum.last).abs() > pcum.last * 0.1 + 2000) continue; // didn't follow it
        r.request = body;
        out.add(r);
      } on RoutingException catch (e) {
        if (e.offline) rethrow;
      } catch (_) {}
    }
    return out;
  }

  /// Lane guidance for [r] from OpenStreetMap lane data (asks the router
  /// again in its "osrm" format, which includes lanes). Empty if none.
  Future<List<LanePoint>> fetchLanes(RouteResult r) async {
    final req = r.request;
    if (req == null || r.points.length < 2) return const [];
    try {
      final j = await _post({...req, 'format': 'osrm'});
      final out = <LanePoint>[];
      for (final route in ((j['routes'] as List?) ?? const []).take(1)) {
        for (final leg in ((route as Map)['legs'] as List? ?? const [])) {
          for (final step in ((leg as Map)['steps'] as List? ?? const [])) {
            for (final x in ((step as Map)['intersections'] as List? ?? const [])) {
              final lanes = (x as Map)['lanes'] as List?;
              final loc = x['location'] as List?;
              if (lanes == null || lanes.length < 2 || loc == null) continue;
              final p = GeoPoint((loc[1] as num).toDouble(), (loc[0] as num).toDouble());
              final sn = snapToLine(r.points, p);
              if (sn.offRouteM > 25) continue; // not on this route
              final segLen = r.cum[sn.segment + 1] - r.cum[sn.segment];
              final lp = LanePoint(
                r.cum[sn.segment] + segLen * sn.fraction,
                lanes.map((l) {
                  final m = l as Map;
                  final arrows = ((m['indications'] as List?) ?? const ['straight'])
                      .map((e) => e.toString())
                      .toList();
                  return Lane(arrows, m['valid'] == true);
                }).toList(),
              );
              if (lp.matters) out.add(lp);
            }
          }
        }
      }
      out.sort((a, b) => a.alongM.compareTo(b.alongM));
      return out;
    } catch (_) {
      return const [];
    }
  }

  Map<String, dynamic> _body(GeoPoint from, GeoPoint to, double? headingDeg,
      {List<ActiveZone> exclude = const [],
      int alternates = 0,
      List<Map<String, dynamic>>? locations,
      List<GeoPoint> vias = const [],
      String viaRoads = 'secondary'}) {
    final start = <String, dynamic>{'lat': from.lat, 'lon': from.lon};
    if (headingDeg != null) {
      start['heading'] = headingDeg.round();
      start['heading_tolerance'] = 45;
    }
    final body = <String, dynamic>{
      'locations': locations ??
          [
            start,
            // Towns you chose to drive through, in order (no stop there).
            // "Pass by": any main road within 2.5 km of the town counts, so
            // the route uses the bypass / main road and never goes into town.
            // "Stay on the highway": any motorway/N-road within 15 km counts,
            // so you pass a big city on its highways (e.g. N3/N2 past Durban).
            for (final v in vias)
              if (v is ViaPoint && v.heading != null)
                {
                  'lat': v.lat,
                  'lon': v.lon,
                  'type': 'through',
                  'heading': v.heading!.round(),
                  'heading_tolerance': 45,
                }
              else if (v is ViaPoint && v.highway)
                {
                  'lat': v.lat,
                  'lon': v.lon,
                  'type': 'through',
                  'radius': highwayViaM,
                  'search_filter': {'min_road_class': 'trunk'},
                }
              else
                {
                  'lat': v.lat,
                  'lon': v.lon,
                  'type': 'through',
                  'radius': 2500,
                  if (viaRoads.isNotEmpty) 'search_filter': {'min_road_class': viaRoads},
                },
            {'lat': to.lat, 'lon': to.lon},
          ],
      'costing': 'auto',
      'costing_options': {
        'auto': {
          'use_tolls': settings.avoidTolls ? 0.0 : 0.5,
          'use_highways': settings.avoidHighways ? 0.0 : 1.0,
          'exclude_unpaved': settings.avoidGravel,
        }
      },
      'directions_options': {'units': 'kilometers', 'language': 'en-US'},
    };
    if (exclude.isNotEmpty) {
      body['exclude_polygons'] = exclude.map((z) {
        final ring = z.outline.map((p) => [p.lon, p.lat]).toList();
        ring.add(ring.first); // close the ring
        return ring;
      }).toList();
    }
    // The router can only offer alternatives between two points.
    if (alternates > 0 && vias.isEmpty && locations == null) body['alternates'] = alternates;
    return body;
  }

  /// Routes with via towns, then removes "spurs": where the route drives into
  /// a via town and comes back out the same way, the via is moved to the road
  /// just before the turn-off, so you carry on past (e.g. N3 -> N2 past Durban).
  Future<Map<String, dynamic>> _postVia(Map<String, dynamic> body) async {
    final j = await _post(body);
    final locs = (body['locations'] as List).cast<Map<String, dynamic>>();
    if (!locs.any((l) => l['type'] == 'through')) return j;
    final List<GeoPoint> pts;
    try {
      pts = _parse(j).points;
    } catch (_) {
      return j;
    }
    if (pts.length < 3) return j;
    final cum = cumulativeDistances(pts);
    var changed = false;
    final newLocs = <Map<String, dynamic>>[];
    for (final l in locs) {
      if (l['type'] != 'through') {
        newLocs.add(l);
        continue;
      }
      final v = GeoPoint((l['lat'] as num).toDouble(), (l['lon'] as num).toDouble());
      final fix = _spurJunction(pts, cum, v);
      if (fix == null) {
        newLocs.add(l);
        continue;
      }
      changed = true;
      newLocs.add({
        'lat': fix.$1.lat,
        'lon': fix.$1.lon,
        'type': 'through',
        'heading': fix.$2.round(),
        'heading_tolerance': 45,
      });
    }
    if (!changed) return j;
    try {
      return await _post({...body, 'locations': newLocs});
    } catch (_) {
      return j;
    }
  }

  /// If the route goes in towards [v] and comes back out the same road,
  /// returns a point on the way in about 300 m before you'd turn off, and the
  /// direction of travel there. Null if there's no such detour.
  (GeoPoint, double)? _spurJunction(List<GeoPoint> pts, List<double> cum, GeoPoint v) {
    final sn = snapToLine(pts, v);
    final tip = (sn.fraction < 0.5 ? sn.segment : sn.segment + 1).clamp(1, pts.length - 2);
    // The way back out (next 40 km).
    var outEnd = tip;
    while (outEnd < pts.length - 1 && cum[outEnd] - cum[tip] < 40000) {
      outEnd++;
    }
    // Walk back along the way in while it runs alongside the way out.
    var k = tip - 1;
    var lastClose = tip;
    while (k >= 0 && cum[tip] - cum[k] < 40000) {
      final d = snapToLine(pts, pts[k], from: tip, to: outEnd).offRouteM;
      if (d > 120) break;
      lastClose = k;
      k--;
    }
    if (k < 0 || cum[tip] - cum[k] >= 40000) return null; // never split: not a detour
    if (cum[tip] - cum[lastClose] < 400) return null; // no real detour
    var q = k;
    while (q > 1 && cum[k] - cum[q] < 300) {
      q--;
    }
    if (q < 1) return null;
    return (pts[q], bearingDeg(pts[q - 1], pts[q]));
  }

  /// Like [_post], but if a "pass by" town has no main road nearby, retries
  /// allowing smaller roads (tertiary), then any road.
  Future<Map<String, dynamic>> _post(Map<String, dynamic> body) async {
    final locs = (body['locations'] as List).cast<Map<String, dynamic>>();
    final hasFilter = locs.any((l) => l.containsKey('search_filter'));
    if (!hasFilter) return _postOnce(body);
    try {
      return await _postOnce(body);
    } on RoutingException catch (e) {
      if (e.offline) rethrow;
    }
    Map<String, dynamic> relaxed(String? cls) => {
          ...body,
          'locations': [
            for (final l in locs)
              if (l.containsKey('search_filter'))
                {
                  ...Map.of(l)..remove('search_filter'),
                  if (cls != null) 'search_filter': {'min_road_class': cls},
                }
              else
                l
          ],
        };
    try {
      return await _postOnce(relaxed('tertiary'));
    } on RoutingException catch (e) {
      if (e.offline) rethrow;
    }
    return _postOnce(relaxed(null));
  }

  /// Plans on the phone when the offline routing data covers every stop,
  /// otherwise (or if that fails) asks the online server.
  Future<Map<String, dynamic>> _postOnce(Map<String, dynamic> body) async {
    final packs = this.packs;
    final stops = (body['locations'] as List)
        .map((l) => GeoPoint(((l as Map)['lat'] as num).toDouble(), (l['lon'] as num).toDouble()))
        .toList();
    String? localError;
    if (packs != null && packs.routingBoxes.isNotEmpty && stops.every(packs.routingCovers)) {
      try {
        final j = await OfflineRouter.route(await packs.tilesDir(), body);
        _lastOffline = true;
        return j;
      } catch (e) {
        localError = e is PlatformException ? (e.message ?? e.code) : e.toString();
      }
    }
    try {
      final j = await _postOnline(body);
      _lastOffline = false;
      return j;
    } on RoutingException catch (e) {
      // No internet, but the phone already gave an answer: report that instead.
      if (e.offline && localError != null) {
        throw RoutingException('No route found: $localError');
      }
      // No internet and no offline data for this trip.
      if (e.offline && packs != null && packs.routingBoxes.isNotEmpty) {
        throw RoutingException(
            'No internet, and this trip goes outside your downloaded provinces. '
            'Download the provinces you drive through under Offline maps.',
            offline: true);
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _postOnline(Map<String, dynamic> body) async {
    http.Response res;
    try {
      res = await http
          .post(Uri.parse(AppConfig.valhallaUrl),
              headers: {
                'Content-Type': 'application/json',
                'User-Agent': AppConfig.userAgent,
              },
              body: jsonEncode(body))
          .timeout(const Duration(seconds: 25));
    } catch (_) {
      throw RoutingException(
          'Could not reach the route server. Check your data connection.',
          offline: true);
    }
    if (res.statusCode != 200) {
      String msg = 'No route found.';
      try {
        final j = jsonDecode(res.body) as Map<String, dynamic>;
        if (j['error'] != null) msg = 'No route found: ${j['error']}';
      } catch (_) {}
      throw RoutingException(msg);
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  RouteResult _parse(Map<String, dynamic> json) {
    final trip = json['trip'] as Map<String, dynamic>;
    final points = <GeoPoint>[];
    final maneuvers = <Maneuver>[];
    for (final legRaw in trip['legs'] as List) {
      final leg = legRaw as Map<String, dynamic>;
      final offset = points.isEmpty ? 0 : points.length - 1;
      final legPts = decodePolyline6(leg['shape'] as String);
      points.addAll(points.isEmpty ? legPts : legPts.skip(1));
      for (final mRaw in leg['maneuvers'] as List) {
        final m = mRaw as Map<String, dynamic>;
        maneuvers.add(Maneuver(
          type: (m['type'] as num).toInt(),
          instruction: m['instruction'] as String? ?? '',
          streets: ((m['street_names'] as List?) ?? const [])
              .map((e) => e.toString())
              .toList(),
          lengthM: ((m['length'] as num?) ?? 0).toDouble() * 1000,
          timeS: ((m['time'] as num?) ?? 0).toDouble(),
          beginIndex: (m['begin_shape_index'] as num).toInt() + offset,
          roundaboutExit: ((m['roundabout_exit_count'] as num?) ?? 0).toInt(),
        ));
      }
    }
    final summary = trip['summary'] as Map<String, dynamic>;
    return RouteResult(
      points,
      maneuvers,
      ((summary['length'] as num?) ?? 0).toDouble() * 1000,
      ((summary['time'] as num?) ?? 0).toDouble(),
    );
  }
}

/// A town to pass on the way. [highway]: stay on the nearby highway
/// (motorway / N-road) instead of the nearest main road.
class ViaPoint extends GeoPoint {
  final bool highway;

  /// Set once the exact spot on the highway has been chosen: pass here,
  /// driving this way.
  final double? heading;
  const ViaPoint(super.lat, super.lon, {this.highway = false, this.heading});
}
