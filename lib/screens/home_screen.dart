import 'dart:io';
import 'dart:async';
import 'dart:math' show Point;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart' as ph;
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:share_plus/share_plus.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../main.dart';
import '../services/car_bridge.dart';
import '../services/nav_engine.dart';
import '../services/place_share.dart';
import '../services/routing_service.dart';
import '../services/settings.dart';
import '../services/trail_service.dart';
import '../services/style_builder.dart';
import '../services/traffic_service.dart';
import '../services/voice_service.dart';
import '../utils/geo.dart';
import 'favourites_screen.dart';
import 'maps_screen.dart';
import 'places_screen.dart';
import 'search_screen.dart';
import 'settings_screen.dart';
import 'zones_screen.dart';

enum Mode { browse, preview, driving }

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final s = Services.i;
  MapLibreMapController? _map;
  BuiltStyle? _style;
  bool _styleNight = false;
  bool _styleBuilt3d = false;

  bool _hasLocation = false;
  StreamSubscription<Position>? _posSub;
  StreamSubscription? _wifiSub;
  Position? _pos;

  Mode _mode = Mode.browse;
  Place? _dest;
  RouteResult? _route;
  bool _loadingRoute = false;
  bool _is3d = false;
  bool _follow = true;
  Timer? _themeTimer;

  // Live traffic
  TrafficCheck? _traffic;
  List<Incident> _incidents = [];
  Timer? _trafficTimer;
  bool _checkingTraffic = false;
  bool _switching = false;

  // Towns/places to drive through on the way, in order
  List<Place> _vias = [];
  final Set<Place> _hwVias = {}; // vias to pass on the highway

  List<GeoPoint> get _viaPts =>
      _vias.map((v) => _hwVias.contains(v) ? ViaPoint(v.lat, v.lon, highway: true) : v.point).toList();

  // Route options to choose from before you drive
  List<RouteResult> _options = [];
  final Map<RouteResult, TrafficCheck?> _optTraffic = {};
  final Set<RouteResult> _tomtomOptions = {};
  final Map<String, RouteResult> _lineToOption = {};

  // Retracing your trail
  bool _retracing = false;
  List<GeoPoint> _retracePath = const [];
  Timer? _trailTimer;

  // Speed limits along the current route: (distance from start, km/h).
  List<(double, int)> _limits = [];
  RouteResult? _limitsFor;

  // Auto 3D in towns
  bool _manual3d = false;
  DateTime _last3dSwitch = DateTime.fromMillisecondsSinceEpoch(0);
  final List<(DateTime, double)> _speedLog = [];
  bool _arrivedShown = false;

  late final NavEngine _nav = NavEngine(voice: s.voice, onOffRoute: _reroute);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _nav.addListener(_onNav);
    // Android Auto: "End" on the car screen ends the trip here too.
    CarBridge.init();
    CarBridge.onAction = (a) {
      if (a == 'end' && _mode == Mode.driving && mounted) _cancel();
    };
    s.settings.addListener(_onSettings);
    _styleNight = s.settings.isNight;
    _buildStyle();
    _startLocation();
    _themeTimer = Timer.periodic(const Duration(minutes: 5), (_) => _onSettings());
    // Redraw your trail as it grows.
    _trailTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (s.settings.showTrail) _drawRoute();
    });
    // Weekly map update check, and catch-up when Wi-Fi comes back.
    Future.delayed(const Duration(seconds: 4), _checkMapUpdates);
    _wifiSub = s.packs.watchWifi(() async {
      if (s.packs.pendingUpdate) await _checkMapUpdates();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _posSub?.cancel();
    _wifiSub?.cancel();
    _themeTimer?.cancel();
    _trafficTimer?.cancel();
    _trailTimer?.cancel();
    s.trail.save();
    _nav.removeListener(_onNav);
    s.settings.removeListener(_onSettings);
    WakelockPlus.disable();
    super.dispose();
  }

  // ---------------- Map style ----------------

  Future<void> _buildStyle() async {
    final want3d = _is3d;
    final built = await s.styles.build(
        night: _styleNight,
        show3d: want3d,
        trafficKey: s.settings.showTraffic ? s.settings.tomtomKey : null);
    if (!mounted) return;
    _styleBuilt3d = want3d;
    final changed = _style?.styleString != built.styleString;
    setState(() => _style = built);
    _sendCar(force: true);
    if (changed && _map != null) {
      try {
        await _map!.setStyle(built.styleString);
      } catch (_) {}
    }
  }

  void _onSettings() {
    final night = s.settings.isNight;
    if (night != _styleNight) {
      _styleNight = night;
      _buildStyle();
    }
    _drawFavourites(); // saved places added, renamed or removed
    if (mounted) setState(() {});
  }

  Future<void> _onStyleLoaded() async {
    await _drawRoute();
    await _apply3dBuildings();
    _favImageReady = false; // a new style forgets its images
    await _drawFavourites(force: true);
  }

  // ---------------- Saved places on the map ----------------

  final Map<String, Place> _symbolToFav = {};
  String _favSig = '';
  bool _favImageReady = false;

  /// Blue pin with a white star, like TomTom's.
  Future<Uint8List> _favPinPng() async {
    const w = 120.0, h = 150.0, cx = 60.0, cy = 60.0;
    final rec = ui.PictureRecorder();
    final c = Canvas(rec, const Rect.fromLTWH(0, 0, w, h));
    c.drawCircle(const Offset(cx, cy + 4), 54,
        Paint()
          ..color = const Color(0x55000000)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5));
    final white = Paint()..color = Colors.white;
    c.drawPath(
        Path()
          ..moveTo(cx - 22, cy + 46)
          ..lineTo(cx + 22, cy + 46)
          ..lineTo(cx, h - 8)
          ..close(),
        white);
    c.drawCircle(const Offset(cx, cy), 54, white);
    c.drawCircle(const Offset(cx, cy), 45, Paint()..color = const Color(0xFF1E88E5));
    final star = Path();
    for (var i = 0; i < 10; i++) {
      final r = i.isEven ? 28.0 : 12.5;
      final a = -math.pi / 2 + i * math.pi / 5;
      final x = cx + r * math.cos(a), y = cy + 2 + r * math.sin(a);
      if (i == 0) {
        star.moveTo(x, y);
      } else {
        star.lineTo(x, y);
      }
    }
    star.close();
    c.drawPath(star, white);
    final img = await rec.endRecording().toImage(w.toInt(), h.toInt());
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  }

  /// Puts your saved places on the map as star pins (only redraws on change).
  Future<void> _drawFavourites({bool force = false}) async {
    final m = _map;
    if (m == null) return;
    final st = s.settings;
    final favs = st.favsOnMap ? List<Place>.of(st.favourites) : const <Place>[];
    final sig = favs.map((f) => '${f.name}|${f.lat}|${f.lon}').join(';');
    if (!force && sig == _favSig) return;
    _favSig = sig;
    try {
      if (!_favImageReady) {
        await m.addImage('sr-fav', await _favPinPng());
        _favImageReady = true;
      }
      try {
        await (m as dynamic).setSymbolIconAllowOverlap(true);
        await (m as dynamic).setSymbolIconIgnorePlacement(true);
      } catch (_) {}
      await m.clearSymbols();
      _symbolToFav.clear();
      if (favs.isEmpty) return;
      final syms = await m.addSymbols([
        for (final f in favs)
          SymbolOptions(
            geometry: LatLng(f.lat, f.lon),
            iconImage: 'sr-fav',
            iconSize: 0.42,
            iconAnchor: 'bottom',
          ),
      ]);
      for (var i = 0; i < syms.length && i < favs.length; i++) {
        _symbolToFav[syms[i].id] = favs[i];
      }
    } catch (_) {
      _favSig = ''; // try again next time
    }
  }

  /// Tapped a star: name, address and a Drive button.
  Future<void> _onFavTapped(Symbol sym) async {
    final f = _symbolToFav[sym.id];
    if (f == null || !mounted) return;
    final here = _here;
    final dist = here == null ? null : formatDistance(distanceM(here, f.point));
    final driving = _mode == Mode.driving;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) {
        final cs = Theme.of(c).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 12, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const CircleAvatar(
                    backgroundColor: Color(0xFF1E88E5), child: Icon(Icons.star, color: Colors.white)),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(f.name, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
                    if (f.address.isNotEmpty && f.address != f.name)
                      Text(f.address,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 15)),
                    if (dist != null)
                      Text(dist, style: TextStyle(color: cs.onSurfaceVariant, fontWeight: FontWeight.w600)),
                  ]),
                ),
                PopupMenuButton<String>(
                  onSelected: (v) => Navigator.pop(c, v),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'share', child: Text('Share')),
                    PopupMenuItem(value: 'rename', child: Text('Rename')),
                    PopupMenuItem(value: 'delete', child: Text('Remove from Saved')),
                  ],
                ),
              ]),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                  onPressed: () => Navigator.pop(c, 'drive'),
                  icon: const Icon(Icons.directions_car),
                  label: Text(driving ? 'Go here instead' : 'Drive'),
                ),
              ),
            ]),
          ),
        );
      },
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'drive':
        if (driving) _cancel();
        _routeTo(f);
      case 'share':
        Share.share(PlaceShare.message([f]), subject: f.name);
      case 'rename':
        final name = await askPlaceName(context, f.name, title: 'Rename');
        if (name == null) return;
        s.settings.removeFavourite(f);
        s.settings.saveFavourite(Place(name, f.address, f.lat, f.lon));
        _toast('Renamed to "$name".');
      case 'delete':
        s.settings.removeFavourite(f);
        _toast('Removed "${f.name}" from Saved.');
    }
  }

  Future<void> _apply3dBuildings() async {
    final ids = _style?.buildingLayerIds ?? const [];
    for (final id in ids) {
      try {
        await _map?.setLayerVisibility(id, _is3d);
      } catch (_) {
        // If layer toggles fail, rebuild the style with buildings on/off,
        // but only if the current style was built the other way.
        if (_styleBuilt3d != _is3d) await _buildStyle();
        return;
      }
    }
  }

  Future<void> _checkMapUpdates() async {
    final msg = await s.packs.weeklyCheck(onUpdated: _buildStyle);
    if (msg != null && mounted) _toast(msg);
  }

  // ---------------- Location ----------------

  Future<void> _startLocation() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      _toast('Please switch on Location (GPS).');
    }
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
      _toast('SafeRoute needs your location to navigate.');
      return;
    }
    setState(() => _hasLocation = true);
    try {
      final first = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(accuracy: LocationAccuracy.high))
          .timeout(const Duration(seconds: 15));
      _onPosition(first, initial: true);
    } catch (_) {}
    _restartGps();
  }

  bool _gpsInBackground = false;

  /// While a trip is running (or background trail recording is on), GPS runs
  /// as an Android foreground service with a notification, so navigation keeps
  /// working with the screen off or another app open.
  void _restartGps() {
    if (!_hasLocation) return;
    final background = _mode == Mode.driving || s.settings.backgroundTrail;
    if (_posSub != null && background == _gpsInBackground) return;
    _posSub?.cancel();
    _gpsInBackground = background;
    final LocationSettings settings = Platform.isAndroid
        ? AndroidSettings(
            accuracy: LocationAccuracy.bestForNavigation,
            distanceFilter: 3,
            intervalDuration: const Duration(seconds: 1),
            foregroundNotificationConfig: background
                ? ForegroundNotificationConfig(
                    notificationTitle: _mode == Mode.driving
                        ? 'SafeRoute SA is navigating'
                        : 'SafeRoute SA is recording your trail',
                    notificationText: _mode == Mode.driving
                        ? 'Keeps guiding you with the screen off. End the trip in the app to stop.'
                        : 'Turn off "Record in background" in Settings to stop.',
                    notificationIcon: const AndroidResource(name: 'ic_launcher', defType: 'mipmap'),
                    enableWakeLock: true,
                    setOngoing: true,
                  )
                : null,
          )
        : const LocationSettings(accuracy: LocationAccuracy.bestForNavigation, distanceFilter: 3);
    _posSub = Geolocator.getPositionStream(locationSettings: settings).listen(_onPosition);
  }

  /// First trip: ask for the notification and to be left alone by battery saver.
  Future<void> _askBackgroundPermissions() async {
    if (!Platform.isAndroid) return;
    try {
      if (await ph.Permission.notification.isDenied) await ph.Permission.notification.request();
      if (!s.settings.askedBattery && !await ph.Permission.ignoreBatteryOptimizations.isGranted) {
        s.settings.update((x) => x.askedBattery = true);
        if (!mounted) return;
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            scrollable: true,
            title: const Text('Keep navigating with the screen off'),
            content: const Text(
                "Samsung's battery saver can stop navigation when the screen is off. "
                'Allow SafeRoute SA to run without battery restrictions?'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Not now')),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Allow')),
            ],
          ),
        );
        if (ok == true) await ph.Permission.ignoreBatteryOptimizations.request();
      }
    } catch (_) {}
  }

  GeoPoint? get _here => _pos == null ? null : GeoPoint(_pos!.latitude, _pos!.longitude);

  void _onPosition(Position p, {bool initial = false}) {
    _pos = p;
    if (_mode != Mode.driving) _sendCar(); // free-drive map on the car screen
    if (s.settings.recordTrail) s.trail.add(p.latitude, p.longitude, p.speed, p.accuracy);
    if (initial && _mode == Mode.browse) {
      _map?.animateCamera(CameraUpdate.newLatLngZoom(LatLng(p.latitude, p.longitude), 14));
    }
    if (_mode == Mode.driving) {
      _nav.onPosition(GeoPoint(p.latitude, p.longitude), p.speed,
          p.heading >= 0 ? p.heading : null);
      _maybeAuto3d();
      _dropPassedVias(GeoPoint(p.latitude, p.longitude));
      if (_follow) _followCamera();
    }
  }

  void _followCamera() {
    final target = _nav.offRoute ? (_here ?? _nav.snapped) : (_nav.snapped ?? _here);
    if (target == null || _map == null) return;
    _map!.animateCamera(
      CameraUpdate.newCameraPosition(CameraPosition(
        target: LatLng(target.lat, target.lon),
        zoom: _is3d ? 17.2 : 16.0,
        bearing: _nav.heading ?? 0,
        tilt: _is3d ? 60 : 0,
      )),
      duration: const Duration(milliseconds: 900),
    );
  }

  // ---------------- Routing ----------------

  Future<void> _pickDestination() async {
    final place = await Navigator.push<Place>(
      context,
      MaterialPageRoute(builder: (_) => SearchScreen(near: _here)),
    );
    if (place != null) _routeTo(place);
  }

  Future<void> _routeTo(Place place, {bool keepVias = false}) async {
    if (!keepVias) _vias = [];
    final from = _here;
    if (from == null) {
      _toast('Waiting for your GPS position…');
      return;
    }
    s.settings.addRecent(place);
    setState(() {
      _dest = place;
      _loadingRoute = true;
      _mode = Mode.preview;
    });
    try {
      final options = await s.routing.routeOptions(from, place.point,
          headingDeg: (_pos?.heading ?? -1) >= 0 ? _pos!.heading : null,
          vias: _viaPts);
      if (!mounted) return;
      final r = options.first;
      setState(() {
        _options = options;
        _optTraffic.clear();
        _tomtomOptions.clear();
        _route = r;
        _traffic = null;
        _incidents = [];
      });
      await _drawRoute();
      _fitAll(options);
      _previewTrafficAll();
      _loadLanes(r);
    } catch (e) {
      _toast(e.toString());
      _cancel();
    } finally {
      if (mounted) setState(() => _loadingRoute = false);
    }
  }

  Future<void> _reroute(GeoPoint from, double? heading) async {
    final dest = _dest;
    if (dest == null) return;
    if (_retracing) {
      _rejoinTrail(from);
      return;
    }
    try {
      RouteResult r;
      try {
        r = await s.routing.route(from, dest.point,
            headingDeg: heading, vias: _viaPts);
      } catch (_) {
        // Try once more without the driving direction (it can confuse the
        // router on big interchanges and when GPS direction is off).
        r = await s.routing.route(from, dest.point, vias: _viaPts);
      }
      if (!mounted || _mode != Mode.driving) return;
      _route = r;
      _nav.setRoute(r);
      await _drawRoute();
      // Belt and braces: draw the new route again once things settle.
      Future.delayed(const Duration(seconds: 2), _drawRoute);
      _drivingTraffic();
      _loadLanes(r);
    } catch (e) {
      // Keep the old route; another attempt follows in 10 seconds.
      _nav.rerouteError = e.toString().replaceFirst('Exception: ', '');
      if (mounted) setState(() {});
    }
  }

  // ---------------- Live traffic ----------------

  /// Live traffic for every route option, plus TomTom's own faster route.
  Future<void> _previewTrafficAll() async {
    if (!s.settings.hasTraffic || _options.isEmpty) return;
    setState(() => _checkingTraffic = true);
    final opts = List.of(_options);
    final checks = await Future.wait(opts.map((o) => s.traffic.check(o.points)));
    if (!mounted || !identical(_options.first, opts.first)) return;
    for (var i = 0; i < opts.length; i++) {
      _optTraffic[opts[i]] = checks[i];
    }
    // TomTom found something quicker than all of these? Offer it as an option.
    TrafficAlt? alt;
    double best = double.infinity;
    for (final o in opts) {
      best = (_optTraffic[o]?.timeS ?? o.totalS) < best ? (_optTraffic[o]?.timeS ?? o.totalS) : best;
      final f = _optTraffic[o]?.faster;
      if (f != null && (alt == null || f.timeS < alt.timeS)) alt = f;
    }
    if (alt != null && _vias.isEmpty && alt.timeS < best - 60 && _options.length < 4) {
      final heading = (_pos?.heading ?? -1) >= 0 ? _pos!.heading : null;
      final r = await s.routing.routeAlong(alt.points, headingDeg: heading);
      if (r != null && mounted && identical(_options.first, opts.first)) {
        r.notes = opts.first.notes;
        _options = [..._options, r];
        _optTraffic[r] = TrafficCheck(alt.timeS, 0, null);
        _tomtomOptions.add(r);
      }
    }
    if (!mounted) return;
    setState(() => _checkingTraffic = false);
    _selectOption(_route ?? _options.first, refit: false);
  }

  // ---------------- Via towns ----------------

  Future<void> _addVia() async {
    final dest = _dest;
    if (dest == null) return;
    final place = await Navigator.push<Place>(
      context,
      MaterialPageRoute(
          builder: (_) => SearchScreen(near: _here, title: 'Pass which town on the way?')),
    );
    if (place == null || !mounted) return;
    final hw = await _askViaMode(place, false);
    if (hw == null || !mounted) return;
    setState(() {
      _vias = [..._vias, place];
      if (hw) _hwVias.add(place);
    });
    _routeTo(dest, keepVias: true);
  }

  /// How to pass a via town: on the highway nearby, or the nearest main road.
  /// Returns true for highway, false for main road, null if cancelled.
  Future<bool?> _askViaMode(Place v, bool current, {bool canMove = false}) {
    return showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Text('How to pass ${v.name}?',
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
          ),
          ListTile(
            leading: const Icon(Icons.add_road),
            title: const Text('Stay on the highway', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text('Use the N-road / motorway near ${v.name}, never into town. Best for cities like Durban.'),
            trailing: current ? const Icon(Icons.check) : null,
            onTap: () => Navigator.pop(c, true),
          ),
          ListTile(
            leading: const Icon(Icons.location_city),
            title: const Text('Nearest main road', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text('Pass right by the town on its main road or bypass. Best for small towns.'),
            trailing: current ? null : const Icon(Icons.check),
            onTap: () => Navigator.pop(c, false),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }

  /// Tap a via chip: change how to pass it.
  Future<void> _editVia(int i) async {
    final v = _vias[i];
    final hw = await _askViaMode(v, _hwVias.contains(v));
    if (hw == null || !mounted || hw == _hwVias.contains(v)) return;
    setState(() => hw ? _hwVias.add(v) : _hwVias.remove(v));
    final dest = _dest;
    if (dest != null) _routeTo(dest, keepVias: true);
  }

  void _removeVia(int i) {
    final dest = _dest;
    setState(() => _vias = [..._vias]..removeAt(i));
    if (dest != null) _routeTo(dest, keepVias: true);
  }

  void _moveVia(int i, int dir) {
    final j = i + dir;
    if (j < 0 || j >= _vias.length) return;
    final list = [..._vias];
    final v = list.removeAt(i);
    list.insert(j, v);
    setState(() => _vias = list);
    if (_dest != null) _routeTo(_dest!, keepVias: true);
  }

  // Where along the current route each via town is passed (route-start metres).
  RouteResult? _viaAlongFor;
  final Map<Place, double> _viaAlong = {};

  /// Once you've driven past a via town, it no longer counts for re-routing.
  void _dropPassedVias(GeoPoint here) {
    final r = _nav.route;
    if (_vias.isEmpty || r == null || _nav.offRoute || r.points.length < 2) return;
    if (!identical(_viaAlongFor, r)) {
      _viaAlong.clear();
      _viaAlongFor = r;
    }
    final first = _vias.first;
    final along = _viaAlong.putIfAbsent(first, () {
      final sn = snapToLine(r.points, first.point);
      return r.cum[sn.segment] + (r.cum[sn.segment + 1] - r.cum[sn.segment]) * sn.fraction;
    });
    if (_nav.progressM > along + 50 || distanceM(here, first.point) < 500) {
      setState(() => _vias = _vias.sublist(1));
      _toast('Passed ${first.name}.');
    }
  }

  Widget _viaRow(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (_vias.isNotEmpty) Text('Via', style: TextStyle(color: cs.onSurfaceVariant, fontWeight: FontWeight.w600)),
          for (var i = 0; i < _vias.length; i++)
            InputChip(
              avatar: CircleAvatar(
                backgroundColor: cs.primary,
                child: Text('${i + 1}', style: TextStyle(color: cs.onPrimary, fontSize: 12)),
              ),
              label: Row(mainAxisSize: MainAxisSize.min, children: [
                Flexible(child: Text(_vias[i].name, overflow: TextOverflow.ellipsis)),
                if (_hwVias.contains(_vias[i])) ...[
                  const SizedBox(width: 4),
                  Icon(Icons.add_road, size: 16, color: cs.primary),
                ],
              ]),
              onDeleted: () => _removeVia(i),
              // Tap: highway or main road. Long-press: move it earlier.
              onPressed: () => _editVia(i),
              tooltip: 'Tap: how to pass it',
            ),
          ActionChip(
            avatar: const Icon(Icons.add_road, size: 18),
            label: Text(_vias.isEmpty ? 'Add via (pass a town on the way)' : 'Add another'),
            onPressed: _addVia,
          ),
        ],
      ),
    );
  }

  /// Tap a route card (or its line on the map) to choose it.
  Future<void> _selectOption(RouteResult r, {bool refit = false}) async {
    setState(() {
      _route = r;
      _traffic = _optTraffic[r];
      _incidents = [];
    });
    _setLimits(_traffic, r, 0);
    await _drawRoute();
    if (refit) _fitRoute(r);
    if (r.lanes.isEmpty) _loadLanes(r);
    if (s.settings.hasTraffic) {
      await _loadIncidents(r.points);
      if (mounted && identical(_route, r)) {
        setState(() {});
        _drawRoute();
      }
    }
  }

  void _onLineTapped(Line line) {
    final r = _lineToOption[line.id];
    if (r != null && _mode == Mode.preview && !identical(r, _route)) _selectOption(r);
  }

  void _fitAll(List<RouteResult> routes) {
    double minLat = 90, maxLat = -90, minLon = 180, maxLon = -180;
    for (final r in routes) {
      for (final p in r.points) {
        if (p.lat < minLat) minLat = p.lat;
        if (p.lat > maxLat) maxLat = p.lat;
        if (p.lon < minLon) minLon = p.lon;
        if (p.lon > maxLon) maxLon = p.lon;
      }
    }
    _map?.animateCamera(CameraUpdate.newLatLngBounds(
      LatLngBounds(southwest: LatLng(minLat, minLon), northeast: LatLng(maxLat, maxLon)),
      left: 60, right: 60, top: 140, bottom: 380,
    ));
  }

  Future<void> _previewTraffic(RouteResult r) async {
    if (!s.settings.hasTraffic) return;
    setState(() => _checkingTraffic = true);
    final results = await Future.wait<Object?>([
      s.traffic.check(r.points),
      _loadIncidents(r.points),
    ]);
    if (!mounted || _route != r) return;
    setState(() {
      _traffic = results[0] as TrafficCheck?;
      _checkingTraffic = false;
    });
    _setLimits(_traffic, r, 0);
    await _drawRoute();
  }

  Future<void> _loadIncidents(List<GeoPoint> pts) async {
    if (pts.isEmpty) return;
    double w = 180, s0 = 90, e = -180, n = -90;
    for (final p in pts) {
      if (p.lon < w) w = p.lon;
      if (p.lon > e) e = p.lon;
      if (p.lat < s0) s0 = p.lat;
      if (p.lat > n) n = p.lat;
    }
    const pad = 0.02;
    final list = await s.traffic.incidents(w - pad, s0 - pad, e + pad, n + pad, pts.first);
    // Keep only incidents on (or right next to) the route.
    _incidents = list.where((i) => snapToLine(pts, i.point).offRouteM < 60).toList();
  }

  /// Use TomTom's faster route (turned into turn-by-turn directions).
  Future<bool> _useFaster({required bool driving}) async {
    final alt = _traffic?.faster;
    if (alt == null || _switching) return false;
    _switching = true;
    try {
      final heading = driving ? _nav.heading : ((_pos?.heading ?? -1) >= 0 ? _pos!.heading : null);
      final path = driving ? [_nav.snapped ?? _here ?? alt.points.first, ...alt.points.skip(1)] : alt.points;
      final r = await s.routing.routeAlong(path, headingDeg: heading);
      if (!mounted || r == null) return false;
      if (driving && _mode != Mode.driving) return false;
      final saved = _traffic!.savingS;
      setState(() {
        _route = r;
        _traffic = TrafficCheck(alt.timeS, 0, null);
      });
      _loadLanes(r);
      if (driving) {
        _nav.setRoute(r);
        _nav.trafficFactor = r.totalS > 0 ? alt.timeS / r.totalS : 1.0;
        s.voice.sayFaster();
        _toast('Faster route: saves ${formatDuration(saved)}.');
        // Fetch speed limits for the new route.
        Future.delayed(const Duration(seconds: 3), _drivingTraffic);
      }
      await _drawRoute();
      return true;
    } finally {
      _switching = false;
    }
  }

  /// While driving: check traffic every 4 minutes.
  void _startTrafficTimer() {
    _trafficTimer?.cancel();
    if (!s.settings.hasTraffic) return;
    _trafficTimer = Timer.periodic(const Duration(minutes: 4), (_) => _drivingTraffic());
  }

  Future<void> _drivingTraffic() async {
    if (_retracing) return; // never swap your trail for a "faster" road
    if (!s.settings.hasTraffic || _mode != Mode.driving || _nav.remainingM < 2000) return;
    final path = _nav.remainingPath();
    final results = await Future.wait<Object?>([
      s.traffic.check(path),
      _loadIncidents(path),
    ]);
    if (!mounted || _mode != Mode.driving) return;
    final check = results[0] as TrafficCheck?;
    if (check != null) {
      final normal = _nav.route == null || _nav.route!.totalM <= 0
          ? 0.0
          : _nav.route!.totalS * _nav.remainingM / _nav.route!.totalM;
      if (normal > 0) _nav.trafficFactor = (check.timeS / normal).clamp(0.5, 4.0);
      setState(() => _traffic = check);
      if (_nav.route != null) _setLimits(check, _nav.route!, _nav.progressM);
      // Never swap the towns you chose to drive through for a "faster" road.
      if (s.settings.autoFaster && _vias.isEmpty && check.faster != null && check.savingS >= 180) {
        await _useFaster(driving: true);
      }
    }
    await _drawRoute();
  }

  // Redraws run one at a time; overlapping requests are merged into one more
  // redraw, and a failed route line is retried (e.g. while the map reloads).
  bool _drawing = false;
  bool _drawAgain = false;

  Future<void> _drawRoute() async {
    if (_drawing) {
      _drawAgain = true;
      return;
    }
    _drawing = true;
    var tries = 0;
    try {
      do {
        _drawAgain = false;
        final ok = await _drawRouteOnce();
        if (!ok && tries++ < 6) {
          await Future.delayed(const Duration(milliseconds: 700));
          _drawAgain = true;
        }
      } while (_drawAgain && mounted);
    } finally {
      _drawing = false;
    }
  }

  /// Draws zones, trail, route options and the route. False if the route line
  /// could not be drawn (the map wasn't ready).
  Future<bool> _drawRouteOnce() async {
    final m = _map;
    if (m == null) return true;
    try {
      await m.clearLines();
      await m.clearCircles();
      await m.clearFills();
    } catch (_) {}
    // Your avoid zones, shaded on the map.
    if (s.settings.avoidZones) {
      try {
        for (final z in s.settings.zones) {
          if (!z.enabled || z.points.length < 3) continue;
          final ring = [...z.points, z.points.first].map((p) => LatLng(p.lat, p.lon)).toList();
          final color = z.nightOnly ? zoneAmber : zoneRed;
          await m.addFill(FillOptions(geometry: [ring], fillColor: color, fillOpacity: 0.18));
          await m.addLine(LineOptions(geometry: ring, lineColor: color, lineWidth: 2, lineOpacity: 0.8));
        }
      } catch (_) {}
    }
    // Your trail (last hour) in orange.
    if (s.settings.showTrail && !_retracing) {
      final trail = s.trail.recent(const Duration(hours: 1));
      // Separate pieces where GPS wasn't recording (no straight lines across gaps).
      final pieces = <List<GeoPoint>>[];
      for (var i = 0; i < trail.length; i++) {
        if (i == 0 || distanceM(trail[i - 1], trail[i]) > TrailService.gapM) pieces.add(<GeoPoint>[]);
        pieces.last.add(trail[i]);
      }
      for (final piece in pieces) {
        if (piece.length < 2) continue;
        try {
          await m.addLine(LineOptions(
            geometry: piece.map((p) => LatLng(p.lat, p.lon)).toList(),
            lineColor: '#FF7043',
            lineWidth: 4,
            lineOpacity: 0.75,
          ));
        } catch (_) {}
      }
    }
    final r = _route;
    if (r == null || _mode == Mode.browse) return true;
    _lineToOption.clear();
    if (_mode == Mode.preview && _options.length > 1) {
      for (final o in _options) {
        if (identical(o, r)) continue;
        try {
          final line = await m.addLine(LineOptions(
            geometry: o.points.map((p) => LatLng(p.lat, p.lon)).toList(),
            lineColor: '#8D99A6',
            lineWidth: 8,
            lineOpacity: 0.9,
          ));
          _lineToOption[line.id] = o;
        } catch (_) {}
      }
    }
    final geom = r.points.map((p) => LatLng(p.lat, p.lon)).toList();
    try {
      await m.addLine(LineOptions(
          geometry: geom, lineColor: _retracing ? '#BF360C' : '#0D47A1', lineWidth: 11, lineOpacity: 0.9));
      await m.addLine(LineOptions(
          geometry: geom, lineColor: _retracing ? '#FF7043' : Brand.routeBlue, lineWidth: 7, lineOpacity: 1));
    } catch (_) {
      return false; // map not ready: try again shortly
    }
    try {
      // Stretches that go through a zone are drawn red.
      for (final h in r.hits) {
        for (final st in h.stretches) {
          if (st.length < 2) continue;
          await m.addLine(LineOptions(
            geometry: st.map((p) => LatLng(p.lat, p.lon)).toList(),
            lineColor: zoneRed,
            lineWidth: 9,
          ));
        }
      }
      final d = r.points.last;
      await m.addCircle(CircleOptions(
        geometry: LatLng(d.lat, d.lon),
        circleRadius: 9,
        circleColor: '#E85D4A',
        circleStrokeWidth: 3,
        circleStrokeColor: '#FFFFFF',
      ));
      for (var i = 0; i < _vias.length; i++) {
        final v = _vias[i];
        await m.addCircle(CircleOptions(
          geometry: LatLng(v.lat, v.lon),
          circleRadius: 9,
          circleColor: '#0E7C7B',
          circleStrokeWidth: 3,
          circleStrokeColor: '#FFFFFF',
        ));
      }
      for (final i in _incidents) {
        await m.addCircle(CircleOptions(
          geometry: LatLng(i.point.lat, i.point.lon),
          circleRadius: 8,
          circleColor: i.color,
          circleStrokeWidth: 2,
          circleStrokeColor: '#FFFFFF',
        ));
      }
    } catch (_) {}
    return true;
  }

  void _fitRoute(RouteResult r) {
    double minLat = 90, maxLat = -90, minLon = 180, maxLon = -180;
    for (final p in r.points) {
      if (p.lat < minLat) minLat = p.lat;
      if (p.lat > maxLat) maxLat = p.lat;
      if (p.lon < minLon) minLon = p.lon;
      if (p.lon > maxLon) maxLon = p.lon;
    }
    _map?.animateCamera(CameraUpdate.newLatLngBounds(
      LatLngBounds(southwest: LatLng(minLat, minLon), northeast: LatLng(maxLat, maxLon)),
      left: 60, right: 60, top: 140, bottom: 300,
    ));
  }

  void _startDriving() {
    final r = _route;
    if (r == null) return;
    setState(() {
      _mode = Mode.driving;
      _follow = true;
      _arrivedShown = false;
    });
    if (s.settings.keepScreenOn) WakelockPlus.enable();
    _manual3d = false;
    _speedLog.clear();
    _restartGps(); // keep running with the screen off
    _askBackgroundPermissions();
    _nav.start(r);
    final t0 = _traffic;
    if (t0 != null && r.totalS > 0) _nav.trafficFactor = (t0.timeS / r.totalS).clamp(0.5, 4.0);
    if (_pos != null) _onPosition(_pos!);
    _followCamera();
    _startTrafficTimer();
    _drawRoute(); // hide the other route options
    // No speed limits yet for this route: fetch them shortly.
    if (s.settings.hasTraffic && !identical(_limitsFor, r)) {
      Future.delayed(const Duration(seconds: 5), _drivingTraffic);
    }
  }

  void _cancel() {
    _vias = [];
    _mode = Mode.browse;
    Future.microtask(() => _sendCar(force: true)); // car screen: trip over
    _restartGps(); // trip over: stop the background service
    _options = [];
    _optTraffic.clear();
    _tomtomOptions.clear();
    _retracing = false;
    _retracePath = const [];
    _trafficTimer?.cancel();
    _limits = [];
    _limitsFor = null;
    _traffic = null;
    _incidents = [];
    _nav.stop();
    WakelockPlus.disable();
    setState(() {
      _mode = Mode.browse;
      _route = null;
      _dest = null;
    });
    _drawRoute();
    _map?.animateCamera(CameraUpdate.tiltTo(0));
  }

  /// Places TomTom's speed-limit changes along [route].
  void _setLimits(TrafficCheck? check, RouteResult route, double fromM) {
    if (check == null || check.limits.isEmpty) return;
    final out = <(double, int)>[];
    final startSeg = route.points.isEmpty
        ? 0
        : snapToLine(route.points, route.points.first).segment; // 0
    for (final l in check.limits) {
      final sn = snapToLine(route.points, l.start, from: startSeg);
      if (sn.offRouteM > 40) continue;
      final segLen = route.cum[sn.segment + 1] - route.cum[sn.segment];
      final along = route.cum[sn.segment] + segLen * sn.fraction;
      if (along + 50 < fromM && out.isNotEmpty) continue;
      out.add((along, l.kmh));
    }
    out.sort((a, b) => a.$1.compareTo(b.$1));
    _limits = out;
    _limitsFor = route;
  }

  /// Speed limit where you are now, if known.
  int? get _currentLimit {
    if (_limits.isEmpty || !identical(_limitsFor, _nav.route)) return null;
    int? kmh;
    for (final l in _limits) {
      if (l.$1 <= _nav.progressM + 10) {
        kmh = l.$2;
      } else {
        break;
      }
    }
    return kmh;
  }

  /// Auto 3D: on in towns (limit 60 or less, or slow driving), off on open roads.
  void _maybeAuto3d() {
    if (!s.settings.auto3d || _manual3d || _mode != Mode.driving) return;
    final now = DateTime.now();
    _speedLog.add((now, _nav.speedKmh));
    _speedLog.removeWhere((e) => now.difference(e.$1).inSeconds > 45);
    if (now.difference(_last3dSwitch).inSeconds < 30) return;
    bool? town;
    final lim = _currentLimit;
    if (lim != null) {
      if (lim <= 60) town = true;
      if (lim >= 80) town = false;
    } else if (_speedLog.length > 5 && now.difference(_speedLog.first.$1).inSeconds >= 30) {
      final avg = _speedLog.fold<double>(0, (a, e) => a + e.$2) / _speedLog.length;
      if (avg < 45) town = true;
      if (avg > 75) town = false;
    }
    if (town == null || town == _is3d) return;
    _last3dSwitch = now;
    setState(() => _is3d = town!);
    _apply3dBuildings();
  }

  Future<void> _loadLanes(RouteResult r) async {
    final lanes = await s.routing.fetchLanes(r);
    if (!mounted) return;
    r.lanes = lanes;
    setState(() {});
  }

  /// Lanes for the next junction ahead that has lane markings.
  LanePoint? _nextLanes() {
    final r = _nav.route;
    if (r == null || r.lanes.isEmpty || _nav.offRoute) return null;
    final window = _nav.speedKmh > 70 ? 1500.0 : 500.0;
    for (final lp in r.lanes) {
      final ahead = lp.alongM - _nav.progressM;
      if (ahead < -10) continue;
      if (ahead > window) return null;
      return lp;
    }
    return null;
  }

  static IconData _laneIcon(String arrow) {
    switch (arrow) {
      case 'slight right':
        return Icons.turn_slight_right;
      case 'right':
        return Icons.turn_right;
      case 'sharp right':
        return Icons.turn_sharp_right;
      case 'slight left':
        return Icons.turn_slight_left;
      case 'left':
        return Icons.turn_left;
      case 'sharp left':
        return Icons.turn_sharp_left;
      case 'uturn':
        return Icons.u_turn_right;
      default:
        return Icons.straight;
    }
  }

  Widget _laneRow(LanePoint lp) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final lane in lp.lanes)
              Container(
                width: 44,
                height: 50,
                margin: const EdgeInsets.only(right: 6),
                decoration: BoxDecoration(
                  color: lane.good ? Colors.white : Colors.white.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (final a in lane.arrows.take(2))
                      Icon(_laneIcon(a),
                          size: lane.arrows.length > 1 ? 20 : 30,
                          color: lane.good ? Brand.tealDark : Colors.white54),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// "Accident ahead · 1.2 km" for the next incident within 5 km.
  String? _nextIncidentText() {
    final r = _nav.route;
    if (r == null || _incidents.isEmpty) return null;
    double? best;
    Incident? which;
    for (final i in _incidents) {
      final sn = snapToLine(r.points, i.point);
      if (sn.offRouteM > 60) continue;
      final segLen = r.cum[sn.segment + 1] - r.cum[sn.segment];
      final along = r.cum[sn.segment] + segLen * sn.fraction - _nav.progressM;
      if (along > 0 && along < 5000 && (best == null || along < best)) {
        best = along;
        which = i;
      }
    }
    if (which == null) return null;
    return '${which.label} ahead · ${formatDistance(best!)}';
  }

  // ---------------- Android Auto ----------------

  DateTime _lastCar = DateTime.fromMillisecondsSinceEpoch(0);
  RouteResult? _carRoute;
  String? _carStyle;

  /// Sends the current trip to the car screen (at most about once a second).
  void _sendCar({bool force = false}) {
    final now = DateTime.now();
    if (!force && now.difference(_lastCar).inMilliseconds < 900) return;
    _lastCar = now;
    final driving = _mode == Mode.driving && _nav.route != null;
    final r = driving ? _nav.route : null;
    final m = driving ? _nav.nextManeuver : null;
    final pos = (driving && !_nav.offRoute ? _nav.snapped : null) ?? _here;
    final action = m == null ? '' : s.voice.action(m);
    final data = <String, dynamic>{
      'navigating': driving,
      'type': m?.type ?? 0,
      'exit': m?.roundaboutExit ?? 0,
      'next': _nav.distToNextM,
      'cue': action.isEmpty ? '' : action[0].toUpperCase() + action.substring(1),
      'street': m?.street ?? '',
      'remainingM': _nav.remainingM,
      'remainingS': _nav.remainingS,
      'offRoute': driving && _nav.offRoute,
      'heading': _nav.heading ?? ((_pos?.heading ?? -1) >= 0 ? _pos!.heading : 0),
      if (pos != null) 'lat': pos.lat,
      if (pos != null) 'lon': pos.lon,
    };
    if (force || !identical(_carRoute, r)) {
      _carRoute = r;
      data['route'] = r == null ? const [] : r.points.map((p) => [p.lon, p.lat]).toList();
    }
    final style = _style?.styleString;
    if (style != null && (force || style != _carStyle)) {
      _carStyle = style;
      data['style'] = style;
    }
    CarBridge.send(data);
  }

  void _onNav() {
    if (!mounted) return;
    _sendCar();
    setState(() {});
    if (_nav.arrived && !_arrivedShown) {
      _arrivedShown = true;
      showDialog(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('You have arrived'),
          content: Text(_dest?.name ?? ''),
          actions: [
            FilledButton(
                onPressed: () {
                  Navigator.pop(c);
                  _cancel();
                },
                child: const Text('Done')),
          ],
        ),
      );
    }
  }

  Future<void> _toggle3d() async {
    if (_mode == Mode.driving) _manual3d = true; // you chose: no auto switching this trip
    setState(() => _is3d = !_is3d);
    await _apply3dBuildings();
    if (_mode == Mode.driving && _follow) {
      _followCamera();
    } else {
      _map?.animateCamera(CameraUpdate.tiltTo(_is3d ? 60 : 0));
    }
  }

  void _shareEta() {
    final dest = _dest;
    final secs = _mode == Mode.driving ? _nav.remainingS : (_route?.totalS ?? 0);
    if (dest == null) return;
    final eta = DateTime.now().add(Duration(seconds: secs.round()));
    final hh = eta.hour.toString().padLeft(2, '0');
    final mm = eta.minute.toString().padLeft(2, '0');
    final link = 'https://www.google.com/maps/search/?api=1&query=${dest.lat},${dest.lon}';
    Share.share("I'm on my way to ${dest.name}. ETA $hh:$mm (${formatDuration(secs)}).\n$link");
  }

  Future<void> _setFavourite(bool isHome) async {
    final place = await Navigator.push<Place>(
      context,
      MaterialPageRoute(
          builder: (_) => SearchScreen(near: _here, title: isHome ? 'Set Home' : 'Set Work')),
    );
    if (place == null) return;
    s.settings.update((st) {
      final p = Place(isHome ? 'Home' : 'Work', place.address.isEmpty ? place.name : place.address,
          place.lat, place.lon);
      if (isHome) {
        st.home = p;
      } else {
        st.work = p;
      }
    });
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  // ---------------- UI ----------------

  @override
  Widget build(BuildContext context) {
    final style = _style;
    return Scaffold(
      body: Stack(
        children: [
          if (style == null)
            const Center(child: CircularProgressIndicator())
          else
            Listener(
              onPointerDown: (_) {
                if (_mode == Mode.driving && _follow) setState(() => _follow = false);
              },
              child: MapLibreMap(
                styleString: style.styleString,
                initialCameraPosition: CameraPosition(
                  target: LatLng(
                    _pos?.latitude ?? -26.2041,
                    _pos?.longitude ?? 28.0473,
                  ),
                  zoom: _pos == null ? 10 : 14,
                ),
                myLocationEnabled: _hasLocation,
                myLocationRenderMode: _hasLocation
                    ? MyLocationRenderMode.gps
                    : MyLocationRenderMode.normal,
                // Zones underneath, route lines and dots on top.
                annotationOrder: const [
                  AnnotationType.fill,
                  AnnotationType.line,
                  AnnotationType.circle,
                  AnnotationType.symbol,
                ],
                compassEnabled: false,
                attributionButtonPosition: AttributionButtonPosition.bottomLeft,
                onMapCreated: (c) {
                  _map = c;
                  c.onLineTapped.add(_onLineTapped);
                  c.onSymbolTapped.add(_onFavTapped);
                },
                onStyleLoadedCallback: _onStyleLoaded,
                onMapLongClick: (Point<double> point, LatLng latLng) {
                  if (_mode == Mode.driving) return;
                  _routeTo(Place('Dropped pin',
                      '${latLng.latitude.toStringAsFixed(5)}, ${latLng.longitude.toStringAsFixed(5)}',
                      latLng.latitude, latLng.longitude));
                },
              ),
            ),
          if (_mode == Mode.driving) ..._drivingOverlay(context) else ..._browseOverlay(context),
        ],
      ),
    );
  }

  Widget _roundButton(IconData icon, VoidCallback onTap, {String? tooltip, Color? color}) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: color ?? cs.surface,
      shape: const CircleBorder(),
      elevation: 4,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Icon(icon, size: 28, semanticLabel: tooltip),
        ),
      ),
    );
  }

  Widget _text3d(VoidCallback onTap) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: _is3d ? cs.primary : cs.surface,
      shape: const CircleBorder(),
      elevation: 4,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: SizedBox(
          width: 56,
          height: 56,
          child: Center(
            child: Text(_is3d ? '3D' : '2D',
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: _is3d ? cs.onPrimary : cs.onSurface)),
          ),
        ),
      ),
    );
  }

  List<Widget> _browseOverlay(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final st = s.settings;
    final offline = _style?.offline ?? false;
    return [
      // Top buttons
      Positioned(
        top: MediaQuery.of(context).padding.top + 12,
        left: 12,
        right: 12,
        child: Row(
          children: [
            _roundButton(Icons.settings, () async {
              await Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen()));
              _buildStyle();
              _restartGps();
            }, tooltip: 'Settings'),
            const SizedBox(width: 10),
            _roundButton(Icons.shield, _openZones,
                tooltip: 'Safety avoid zones',
                color: s.settings.avoidZones && s.settings.zones.any((z) => z.enabled)
                    ? const Color(0xFFE53935)
                    : null),
            const Spacer(),
            if (!offline)
              Expanded(
                flex: 6,
                child: Material(
                  color: Brand.amber,
                  borderRadius: BorderRadius.circular(24),
                  elevation: 4,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(24),
                    onTap: _openMaps,
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Text('Online map · Tap to download your province',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.black, fontWeight: FontWeight.w600)),
                    ),
                  ),
                ),
              ),
            const Spacer(),
            _roundButton(Icons.download_for_offline, _openMaps, tooltip: 'Offline maps'),
          ],
        ),
      ),
      // Right-side buttons
      Positioned(
        right: 12,
        bottom: _mode == Mode.preview ? 250 : 200,
        child: Column(
          children: [
            _trailButtons(),
            const SizedBox(height: 12),
            _text3d(_toggle3d),
            const SizedBox(height: 12),
            _roundButton(Icons.my_location, () {
              final h = _here;
              if (h != null) {
                _map?.animateCamera(CameraUpdate.newLatLngZoom(LatLng(h.lat, h.lon), 15));
              }
            }, tooltip: 'My location'),
          ],
        ),
      ),
      // Bottom card
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        child: Container(
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            boxShadow: const [BoxShadow(blurRadius: 12, color: Colors.black26)],
          ),
          padding: EdgeInsets.fromLTRB(16, 16, 16, MediaQuery.of(context).padding.bottom + 16),
          child: _mode == Mode.preview ? _previewCard(cs) : _whereTo(cs, st),
        ),
      ),
    ];
  }

  Future<void> _openMaps() async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => const MapsScreen()));
    _buildStyle();
  }

  Widget _whereTo(ColorScheme cs, Settings st) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: _pickDestination,
          borderRadius: BorderRadius.circular(28),
          child: Container(
            height: 56,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(28),
            ),
            child: Row(children: [
              Icon(Icons.search, color: cs.primary, size: 28),
              const SizedBox(width: 12),
              Text('Where to?',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
            ]),
          ),
        ),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: _favButton(Icons.home, 'Home', st.home, true)),
          const SizedBox(width: 8),
          Expanded(child: _favButton(Icons.work, 'Work', st.work, false)),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 52),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(26)),
              ),
              icon: const Icon(Icons.star),
              label: const FittedBox(
                  fit: BoxFit.scaleDown, child: Text('Saved', maxLines: 1, style: TextStyle(fontSize: 16))),
              onPressed: _openFavourites,
            ),
          ),
        ]),
        // Recent destinations: tap to go again, ✕ to remove.
        if (st.recents.isNotEmpty)
          SizedBox(
            height: 48,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(top: 8),
              children: [
                for (final p in st.recents.take(8))
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: InputChip(
                      avatar: const Icon(Icons.history, size: 18),
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 150),
                        child: Text(p.name, overflow: TextOverflow.ellipsis),
                      ),
                      onPressed: () => _routeTo(p),
                      onDeleted: () {
                        st.removeRecent(p);
                        setState(() {});
                      },
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _favButton(IconData icon, String label, Place? place, bool isHome) {
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 52),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(26)),
      ),
      icon: Icon(place == null ? Icons.add : icon),
      label: FittedBox(fit: BoxFit.scaleDown, child: Text(label, maxLines: 1, style: const TextStyle(fontSize: 16))),
      onPressed: () => place == null ? _setFavourite(isHome) : _routeTo(place),
      onLongPress: () => _setFavourite(isHome),
    );
  }

  /// While driving: find a place along your route and go there instead.
  Future<void> _findWhileDriving() async {
    final here = _here;
    if (here == null) return;
    final place = await Navigator.push<Place>(
      context,
      MaterialPageRoute(builder: (_) => PlacesScreen(here: here, route: _nav.remainingPath())),
    );
    if (place == null || !mounted) return;
    _nav.stop();
    _trafficTimer?.cancel();
    await _routeTo(place);
    if (mounted && _route != null && _mode == Mode.preview) _startDriving();
  }

  // ---------------- Retrace your trail ----------------

  /// Orange history button switches your trail on/off on the map.
  /// While it's on, a "Retrace" button next to it lets you drive it back.
  Widget _trailButtons() {
    final on = s.settings.showTrail;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      if (on)
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFFF7043),
              foregroundColor: Colors.white,
              minimumSize: const Size(0, 48),
            ),
            onPressed: _showRetrace,
            icon: const Icon(Icons.u_turn_left),
            label: const Text('Retrace'),
          ),
        ),
      _roundButton(
        Icons.history,
        _toggleTrail,
        tooltip: on ? 'Hide my trail' : 'Show my trail',
        color: on ? const Color(0xFFFF7043) : null,
      ),
    ]);
  }

  void _toggleTrail() {
    s.settings.update((x) => x.showTrail = !x.showTrail);
    setState(() {});
    _drawRoute();
    _toast(s.settings.showTrail ? 'Showing your trail (last hour). Tap Retrace to drive it back.' : 'Trail hidden.');
  }

  String _ago(DateTime t) {
    final m = DateTime.now().difference(t).inMinutes;
    if (m < 60) return '$m min ago';
    return '${m ~/ 60} h ${m % 60} min ago';
  }

  Future<void> _showRetrace() async {
    final here = _here;
    final trail = s.trail;
    if (here == null || trail.points.length < 3) {
      _toast(s.settings.recordTrail
          ? 'No trail yet. Your trail is recorded while the app is open and you are driving.'
          : 'Trail recording is off. Turn it on in Settings.');
      return;
    }
    final start = trail.tripStartIndex();
    final options = <(String, String, int)>[];
    final startPath = trail.pathBack(here, start);
    options.add((
      'Back to where this trip started',
      '${formatDistance(trail.lengthM(startPath))} · ${_ago(trail.points[start].time)}',
      start
    ));
    for (final mins in [5, 10, 20, 30]) {
      final i = trail.indexAgo(Duration(minutes: mins));
      if (i <= start || i >= trail.points.length - 2) continue;
      final path = trail.pathBack(here, i);
      options.add(('Back $mins minutes', formatDistance(trail.lengthM(path)), i));
    }
    final chosen = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Text('Get out the way you came in',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Text('Follows the exact streets you drove, in reverse. Watch for one-way streets.'),
          ),
          for (final o in options)
            ListTile(
              leading: const Icon(Icons.history, color: Color(0xFFFF7043)),
              title: Text(o.$1, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(o.$2),
              onTap: () => Navigator.pop(c, o.$3),
            ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (chosen == null || !mounted) return;
    // Where GPS wasn't recording, follow the real roads instead of a straight line.
    _toast('Finding the roads you drove…');
    setState(() => _loadingRoute = true);
    final (path, gaps, unfilled) = await trail.pathBackOnRoads(here, chosen, (a, b) async {
      final r = await s.routing.route(a, b);
      return r.points;
    });
    if (!mounted) return;
    setState(() => _loadingRoute = false);
    if (path.length < 2 || trail.lengthM(path) < 60) {
      _toast('You are already there.');
      return;
    }
    _startRetrace(path);
    if (unfilled > 0) {
      _toast('Part of your trail was not recorded and no road could be found for it. Follow the roads, not the straight line.');
    } else if (gaps > 0 && !s.settings.backgroundTrail) {
      _toast('Tip: turn on "Record in background" in Settings so the whole trip is recorded with the screen off.');
    }
  }

  void _startRetrace(List<GeoPoint> path) {
    if (_mode == Mode.driving) _nav.stop();
    final r = s.trail.routeFromPath(path);
    final end = path.last;
    setState(() {
      _options = [];
      _retracing = true;
      _retracePath = path;
      _dest = Place('Back along your trail', '', end.lat, end.lon);
      _route = r;
      _traffic = null;
      _incidents = [];
      _mode = Mode.preview;
    });
    _startDriving();
    _drawRoute();
  }

  /// Off the trail while retracing: lead you back onto it, then follow it.
  void _rejoinTrail(GeoPoint from) {
    final path = _retracePath;
    if (path.length < 2) return;
    final sn = snapToLine(path, from);
    final rest = path.sublist((sn.segment + 1).clamp(0, path.length - 1));
    final newPath = [from, ...rest];
    if (newPath.length < 2) return;
    final r = s.trail.routeFromPath(newPath);
    _route = r;
    _nav.setRoute(r);
    if (sn.offRouteM > 300) {
      _nav.rerouteError = 'You are ${formatDistance(sn.offRouteM)} from your trail. Head back to the orange line.';
    }
    _drawRoute();
    if (mounted) setState(() {});
  }

  Future<void> _openZones() async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => ZonesScreen(start: _here)));
    if (!mounted) return;
    setState(() {});
    // Zones may have changed: work out the route again.
    if (_mode == Mode.preview && _dest != null) {
      _routeTo(_dest!);
    } else {
      _drawRoute();
    }
  }

  Future<void> _openFavourites() async {
    final place = await Navigator.push<Place>(
      context,
      MaterialPageRoute(builder: (_) => FavouritesScreen(near: _here)),
    );
    if (place != null) _routeTo(place);
  }

  /// Star button: save the destination under a name, or remove it.
  Future<void> _toggleFavourite() async {
    final dest = _dest;
    if (dest == null) return;
    final st = s.settings;
    final existing = st.favouriteAt(dest);
    if (existing != null) {
      st.removeFavourite(existing);
      _toast('Removed "${existing.name}" from Saved.');
      setState(() {});
      return;
    }
    final name = await askPlaceName(context, dest.name == 'Dropped pin' ? '' : dest.name);
    if (name == null) return;
    final saved = Place(name, dest.address.isEmpty ? dest.name : dest.address, dest.lat, dest.lon);
    st.saveFavourite(saved);
    setState(() => _dest = saved);
    _toast('Saved "$name".');
  }

  /// Route choices side by side: time (with traffic), distance, main roads.
  Widget _optionCards(ColorScheme cs) {
    double timeOf(RouteResult o) => _optTraffic[o]?.timeS ?? o.totalS;
    final fastest = _options.reduce((a, b) => timeOf(a) <= timeOf(b) ? a : b);
    final shortest = _options.reduce((a, b) => a.totalM <= b.totalM ? a : b);
    return SizedBox(
      height: 112,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (final o in _options)
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () => _selectOption(o),
                child: Container(
                  width: 156,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: identical(o, _route) ? cs.primaryContainer : cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                        color: identical(o, _route) ? cs.primary : Colors.transparent, width: 2.5),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Text(formatDuration(timeOf(o)),
                          style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                              color: (_optTraffic[o]?.delayS ?? 0) >= 300 ? const Color(0xFFD32F2F) : cs.primary)),
                      if (o.passesZones) ...[
                        const SizedBox(width: 4),
                        const Icon(Icons.warning_amber, color: Color(0xFFE53935), size: 20),
                      ],
                    ]),
                    Text(formatDistance(o.totalM), style: const TextStyle(fontWeight: FontWeight.w600)),
                    if (o.via.isNotEmpty)
                      Text('via ${o.via}', maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
                    const Spacer(),
                    Text(
                      o.passesZones
                          ? 'Through a zone'
                          : _tomtomOptions.contains(o)
                              ? 'Faster with traffic'
                              : identical(o, fastest)
                                  ? 'Fastest'
                                  : identical(o, shortest)
                                      ? 'Shortest'
                                      : 'Alternative',
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: o.passesZones ? const Color(0xFFE53935) : cs.onSurfaceVariant),
                    ),
                  ]),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _zoneWarning(RouteResult r) {
    final lines = <String>[
      ...r.notes,
      for (final h in r.hits) 'Goes through "${h.zone.name}" for ${formatDistance(h.metres)}.',
    ];
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFE53935).withValues(alpha: 0.15),
        border: Border.all(color: const Color(0xFFE53935), width: 2),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Icon(Icons.warning_amber, color: Color(0xFFE53935), size: 30),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(r.passesZones ? 'No route avoids your zones' : 'Safety note',
                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
            const SizedBox(height: 4),
            ...lines.map((l) => Text(l)),
            if (r.passesZones) const Text('The red part of the route is inside the zone.'),
          ]),
        ),
      ]),
    );
  }

  Widget _previewCard(ColorScheme cs) {
    final r = _route;
    final isFav = _dest != null && s.settings.favouriteAt(_dest!) != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          Expanded(
            child: Text(_dest?.name ?? '',
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          ),
          IconButton(
            iconSize: 32,
            tooltip: isFav ? 'Remove from Saved' : 'Save this place',
            onPressed: _toggleFavourite,
            icon: Icon(isFav ? Icons.star : Icons.star_border,
                color: isFav ? Brand.amber : cs.onSurfaceVariant),
          ),
        ]),
        if ((_dest?.address ?? '').isNotEmpty)
          Text(_dest!.address, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: cs.onSurfaceVariant)),
        if (!_retracing) _viaRow(cs),
        const SizedBox(height: 10),
        if (_loadingRoute)
          const Padding(
            padding: EdgeInsets.all(12),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (r != null) ...[
          if (_options.length > 1)
            _optionCards(cs)
          else
            Text('${formatDuration(_traffic?.timeS ?? r.totalS)} · ${formatDistance(r.totalM)}',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: cs.primary)),
          if (r.plannedOffline)
            Row(children: [
              Icon(Icons.offline_bolt, size: 18, color: cs.primary),
              const SizedBox(width: 4),
              Text('Planned on your phone (no data needed)',
                  style: TextStyle(color: cs.onSurfaceVariant)),
            ]),
          if (_checkingTraffic)
            Text('Checking live traffic…', style: TextStyle(color: cs.onSurfaceVariant))
          else if (_traffic != null)
            Text(
              _traffic!.delayS >= 60
                  ? 'Includes ${formatDuration(_traffic!.delayS)} of traffic delay'
                  : 'Traffic is light',
              style: TextStyle(
                  color: _traffic!.delayS >= 300 ? const Color(0xFFD32F2F) : cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600),
            )
          else if (!s.settings.hasTraffic)
            Text('No live traffic: add your TomTom key in Settings',
                style: TextStyle(color: cs.onSurfaceVariant)),
          if (_incidents.isNotEmpty)
            Text(
              '${_incidents.length} incident(s) on this route: '
              '${_incidents.map((i) => i.label).toSet().join(', ')}',
              style: const TextStyle(color: Color(0xFFD32F2F), fontWeight: FontWeight.w600),
            ),
        ],
        if (r != null && !_loadingRoute && (r.passesZones || r.notes.isNotEmpty))
          _zoneWarning(r)
        else if (r != null && !_loadingRoute && s.settings.activeZones().isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(children: [
              const Icon(Icons.verified_user, color: Color(0xFF43A047), size: 20),
              const SizedBox(width: 6),
              Text('Avoids all your zones', style: TextStyle(color: cs.onSurfaceVariant)),
            ]),
          ),
        const SizedBox(height: 14),
        Row(children: [
          IconButton.filledTonal(
              iconSize: 28, onPressed: _cancel, icon: const Icon(Icons.close), tooltip: 'Cancel'),
          const SizedBox(width: 8),
          IconButton.filledTonal(
              iconSize: 28, onPressed: r == null ? null : _shareEta,
              icon: const Icon(Icons.share), tooltip: 'Share ETA'),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton.icon(
              style: r != null && r.passesZones
                  ? FilledButton.styleFrom(backgroundColor: const Color(0xFFE53935))
                  : null,
              onPressed: r == null ? null : _startDriving,
              icon: Icon(r != null && r.passesZones ? Icons.warning_amber : Icons.navigation),
              label: Text(r != null && r.passesZones ? 'Drive anyway' : 'Go'),
            ),
          ),
        ]),
      ],
    );
  }

  List<Widget> _drivingOverlay(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final m = _nav.nextManeuver;
    final top = MediaQuery.of(context).padding.top;
    final eta = DateTime.now().add(Duration(seconds: _nav.remainingS.round()));
    final etaText =
        '${eta.hour.toString().padLeft(2, '0')}:${eta.minute.toString().padLeft(2, '0')}';
    final actionText = m == null ? '' : s.voice.action(m);
    return [
      // Next turn banner
      Positioned(
        top: top + 8,
        left: 10,
        right: 10,
        child: Material(
          color: Brand.teal,
          borderRadius: BorderRadius.circular(20),
          elevation: 6,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(_nav.offRoute ? Icons.wrong_location : VoiceService.iconFor(m), color: Colors.white, size: 56),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(_nav.offRoute ? (s.voice.lang == 'af' ? 'Van roete af' : 'Off route') : formatDistance(_nav.distToNextM),
                      style: const TextStyle(
                          color: Colors.white, fontSize: 30, fontWeight: FontWeight.w800)),
                  Text(
                    m == null || m.street.isEmpty
                        ? (actionText.isEmpty ? '' : actionText[0].toUpperCase() + actionText.substring(1)) +
                            (_retracing ? (s.voice.lang == 'af' ? ' · terug op jou spoor' : ' · retracing your trail') : '')
                        : m.street,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600),
                  ),
                ]),
              ),
            ]),
            if (_nextLanes() != null) _laneRow(_nextLanes()!),
            ]),
          ),
        ),
      ),
      if (!_nav.rerouting && !_nav.offRoute && (_nav.route?.passesZones ?? false))
        Positioned(
          top: top + (_nextLanes() != null ? 180 : 120),
          left: 0,
          right: 0,
          child: Center(
            child: Chip(
              backgroundColor: const Color(0xFFE53935),
              avatar: const Icon(Icons.warning_amber, color: Colors.white, size: 18),
              label: Text('Route passes "${_nav.route!.hits.first.zone.name}"',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
            ),
          ),
        ),
      if (_nextIncidentText() != null)
        Positioned(
          top: top + (_nextLanes() != null ? 230 : 170),
          left: 0,
          right: 0,
          child: Center(
            child: Chip(
              backgroundColor: const Color(0xFFFB8C00),
              avatar: const Icon(Icons.report, color: Colors.white, size: 18),
              label: Text(_nextIncidentText()!,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
            ),
          ),
        ),
      if (!_nav.rerouting && _nav.offRoute && _nav.rerouteError != null)
        Positioned(
          top: top + (_nextLanes() != null ? 180 : 120),
          left: 16,
          right: 16,
          child: Center(
            child: Material(
              color: const Color(0xFFD32F2F),
              borderRadius: BorderRadius.circular(16),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: Text(
                  "Can't find a new route yet (trying again): ${_nav.rerouteError}",
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ),
        ),
      if (_nav.rerouting)
        Positioned(
          top: top + (_nextLanes() != null ? 180 : 120),
          left: 0,
          right: 0,
          child: Center(
            child: Chip(
              avatar: const SizedBox(
                  width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              label: Text(s.voice.lang == 'af' ? 'Herbereken…' : 'Recalculating…'),
            ),
          ),
        ),
      // Speed limit sign and your speed (red when you're over the limit)
      Positioned(
        left: 12,
        bottom: 150 + MediaQuery.of(context).padding.bottom,
        child: Builder(builder: (context) {
          final limit = _currentLimit;
          final over = limit != null && _nav.speedKmh > limit + 5;
          return Column(mainAxisSize: MainAxisSize.min, children: [
            if (limit != null)
              Container(
                width: 64,
                height: 64,
                margin: const EdgeInsets.only(bottom: 10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFFD32F2F), width: 7),
                  boxShadow: const [BoxShadow(blurRadius: 8, color: Colors.black26)],
                ),
                child: Center(
                  child: Text('$limit',
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.w900, color: Colors.black)),
                ),
              ),
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: over ? const Color(0xFFD32F2F) : cs.surface,
                shape: BoxShape.circle,
                boxShadow: const [BoxShadow(blurRadius: 8, color: Colors.black26)],
              ),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Text(_nav.speedKmh.round().toString(),
                    style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                        color: over ? Colors.white : null)),
                Text('km/h', style: TextStyle(fontSize: 11, color: over ? Colors.white : null)),
              ]),
            ),
          ]);
        }),
      ),
      // Right buttons
      Positioned(
        right: 12,
        bottom: 150 + MediaQuery.of(context).padding.bottom,
        child: Column(children: [
          if (!_retracing) ...[
            _roundButton(Icons.search, _findWhileDriving, tooltip: 'Find fuel, food, police…'),
            const SizedBox(height: 12),
            _trailButtons(),
            const SizedBox(height: 12),
          ],
          _text3d(_toggle3d),
          const SizedBox(height: 12),
          _roundButton(s.settings.voiceOn ? Icons.volume_up : Icons.volume_off, () {
            s.settings.update((st) => st.voiceOn = !st.voiceOn);
            if (!s.settings.voiceOn) s.voice.stop();
          }, tooltip: 'Voice'),
          if (!_follow) ...[
            const SizedBox(height: 12),
            _roundButton(Icons.navigation, () {
              setState(() => _follow = true);
              _followCamera();
            }, tooltip: 'Recenter', color: Brand.amber),
          ],
        ]),
      ),
      // Bottom bar
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        child: Container(
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            boxShadow: const [BoxShadow(blurRadius: 12, color: Colors.black26)],
          ),
          padding: EdgeInsets.fromLTRB(16, 14, 16, MediaQuery.of(context).padding.bottom + 14),
          child: Row(children: [
            IconButton.filled(
              style: IconButton.styleFrom(backgroundColor: Brand.coral),
              iconSize: 30,
              onPressed: _cancel,
              icon: const Icon(Icons.close, color: Colors.white),
              tooltip: 'End trip',
            ),
            Expanded(
              child: Column(children: [
                Text(etaText,
                    style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800, color: cs.primary)),
                Text('${formatDuration(_nav.remainingS)} · ${formatDistance(_nav.remainingM)}',
                    style: const TextStyle(fontSize: 16)),
              ]),
            ),
            IconButton.filledTonal(
                iconSize: 28, onPressed: _shareEta, icon: const Icon(Icons.share), tooltip: 'Share ETA'),
          ]),
        ),
      ),
    ];
  }
}
